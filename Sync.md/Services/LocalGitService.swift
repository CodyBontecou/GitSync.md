import Foundation
import Darwin
import Clibgit2
import Clibgit2Sys
import libgit2

// MARK: - Errors

enum LocalGitError: LocalizedError {
    case notCloned
    case invalidRemoteURL
    case cloneFailed(String)
    case fetchFailed(String)
    case pushFailed(String)
    case commitFailed(String)
    case noChanges
    case stashNothingToSave
    case stashNotFound(Int)
    case stashApplyConflict
    case pullBlockedByLocalChanges
    /// A commit would record pre-pull file versions over HEAD (issue #130).
    case pullNotFinished(paths: [String])
    case pullDiverged
    case pullRemoteBranchMissing(String)
    case wrongBranch(expected: String, actual: String)
    /// HEAD points at a commit instead of a branch (an interrupted rebase,
    /// or a commit checked out in another Git app). Pull has no branch to
    /// fast-forward until the person switches back to one.
    case detachedHead
    case checkoutBlockedByLocalChanges
    case branchAlreadyExists(String)
    case branchNotFound(String)
    case branchIsCurrent(String)
    case mergeBlockedByLocalChanges
    case mergeConflictsDetected
    case rebaseConflictsDetected
    case revertBlockedByLocalChanges
    case noMergeInProgress
    case noRebaseInProgress
    case conflictPathNotFound(String)
    case tagAlreadyExists(String)
    case tagNotFound(String)
    case repositoryCorrupted(String)
    case indexLocked
    /// A Git lock file (`HEAD.lock`, `refs/heads/<branch>.lock`, …) could not
    /// be created. `path` is the full lock path (the message shows it from the
    /// `.git` folder on, see `displayLockPath`); `existedSince` is set when
    /// the file already existed, otherwise `reason` carries the OS error
    /// (issue #180).
    case lockFileUnavailable(path: String, existedSince: Date?, reason: String)

    /// A lock path as shown to the user: from the repository's `.git` folder
    /// on (`.git/refs/heads/main.lock`), since the full app-container path
    /// fills most of an alert. A Git directory not named `.git` keeps the
    /// full path.
    static func displayLockPath(_ path: String) -> String {
        guard let range = path.range(of: "/.git/") else { return path }
        return String(path[path.index(after: range.lowerBound)...])
    }
    case lfsFailed(String)
    case lfsEndpointApprovalRequired(String)
    case lfsHydrationBlockedByLocalChanges(String)
    case invalidAuthorIdentity(String)
    case authenticationFailed(String)
    /// The remote's server isn't the one saved for this repository.
    case remoteServerNotApproved(String)
    /// The GitHub token is only for https://github.com.
    case gitHubTokenNotAllowed(String)
    case sshHostKeyTrustRequired(GitLFSSSHHostKeyTrustError)
    case libgit2(String)

    var errorDescription: String? {
        switch self {
        case .notCloned:
            return String(localized: "Repository not cloned yet. Clone it first.")
        case .invalidRemoteURL:
            return String(localized: "Invalid remote URL.")
        case .cloneFailed(let msg):
            return String(localized: "Clone failed: \(msg)")
        case .fetchFailed(let msg):
            return String(localized: "Fetch failed: \(msg)")
        case .pushFailed(let msg):
            return String(localized: "Push failed: \(msg)")
        case .commitFailed(let msg):
            return String(localized: "Commit failed: \(msg)")
        case .noChanges:
            return String(localized: "No changes to commit.")
        case .stashNothingToSave:
            return String(localized: "No local changes to stash.")
        case .stashNotFound(let index):
            return String(localized: "Stash at index \(index) was not found.")
        case .stashApplyConflict:
            return String(localized: "Applying stash would overwrite local changes. Commit, stash, or discard local edits first.")
        case .pullBlockedByLocalChanges:
            return String(localized: "Pull blocked to protect local edits. Commit, stash, or discard local changes first.")
        case .pullNotFinished(let paths):
            return paths.count == 1
                ? String(localized: "The last pull didn't finish updating 1 file, so committing now would undo that incoming change. Pull again and tap Finish Update first.")
                : String(localized: "The last pull didn't finish updating \(paths.count) files, so committing now would undo those incoming changes. Pull again and tap Finish Update first.")
        case .pullDiverged:
            return String(localized: "Pull requires a merge because local and remote have diverged.")
        case .pullRemoteBranchMissing(let branch):
            return String(localized: "Remote branch '\(branch)' was not found on origin.")
        case .wrongBranch(let expected, let actual):
            return String(localized: "Background Sync expected branch '\(expected)', but '\(actual)' is checked out.")
        case .detachedHead:
            return String(localized: "This vault isn't on a branch (detached HEAD), so there is nothing to pull into. Open Git Tools, switch to a branch, then pull again.")
        case .checkoutBlockedByLocalChanges:
            return String(localized: "Switching branches is blocked to protect local edits. Commit, stash, or discard changes first.")
        case .branchAlreadyExists(let name):
            return String(localized: "Branch '\(name)' already exists.")
        case .branchNotFound(let name):
            return String(localized: "Branch '\(name)' was not found.")
        case .branchIsCurrent(let name):
            return String(localized: "Cannot delete the currently checked out branch '\(name)'.")
        case .mergeBlockedByLocalChanges:
            return String(localized: "Merge is blocked to protect local edits. Commit, stash, or discard changes first.")
        case .mergeConflictsDetected:
            return String(localized: "Merge produced conflicts that require manual resolution.")
        case .rebaseConflictsDetected:
            return String(localized: "Rebase produced conflicts that require manual resolution.")
        case .revertBlockedByLocalChanges:
            return String(localized: "Revert is blocked to protect local edits. Commit, stash, or discard changes first.")
        case .noMergeInProgress:
            return String(localized: "No merge is currently in progress.")
        case .noRebaseInProgress:
            return String(localized: "No rebase is currently in progress.")
        case .conflictPathNotFound(let path):
            return String(localized: "No active conflict found for '\(path)'.")
        case .tagAlreadyExists(let name):
            return String(localized: "Tag '\(name)' already exists.")
        case .tagNotFound(let name):
            return String(localized: "Tag '\(name)' was not found.")
        case .repositoryCorrupted(let msg):
            return String(localized: "Repository corrupted: \(msg). Try removing and re-cloning.")
        case .indexLocked:
            return String(localized: "The Git index is locked. Wait for other Git operations to finish, then try again. If nothing else is using this repository, tap Remove Lock in the vault's Git tab.")
        case .lockFileUnavailable(let fullPath, let existedSince, let reason):
            let path = Self.displayLockPath(fullPath)
            if let existedSince {
                let created = min(existedSince, Date()).formatted(.relative(presentation: .named))
                return String(localized: "Could not lock \(path): the lock file already exists (created \(created)). Another Git operation may still be running, or an earlier one was interrupted. If nothing else is using this repository, tap Remove Lock in the vault's Git tab.")
            }
            return String(localized: "Could not lock \(path): \(reason)")
        case .lfsFailed(let msg):
            return String(localized: "Git LFS failed: \(msg)")
        case .remoteServerNotApproved(let address):
            return String(localized: "Stopped to protect your credentials and commits: this repository's Git configuration points to \(address), which isn't the server saved in GitSync.md. If you trust it, review the address in this vault's settings.")
        case .gitHubTokenNotAllowed(let address):
            return String(localized: "Your GitHub token is only used with https://github.com, not \(address). Choose another authentication method in this vault's settings.")
        case .lfsEndpointApprovalRequired(let endpoint):
            return String(localized: "Git LFS endpoint \(endpoint) is not the repository's own server, so no saved credentials were sent and no request was made. Approve it under Repository Settings → Git LFS endpoint to continue.")
        case .lfsHydrationBlockedByLocalChanges:
            return String(localized: "Pull blocked to protect local edits. Commit, stash, or discard local changes first.")
        case .invalidAuthorIdentity(let msg):
            return String(localized: "Git author identity is missing or invalid. \(msg) Open repository settings and set Author Name and Author Email.")
        case .authenticationFailed(let msg):
            return String(localized: "Authentication failed: \(msg)")
        case .sshHostKeyTrustRequired(let error):
            return error.localizedDescription
        case .libgit2(let msg):
            return String(localized: "Git error: \(msg)")
        }
    }
}

/// Preserves the exact app-created commit when a later publication step fails.
/// Callers must not infer this SHA from a branch that another Git client may
/// have advanced after the commit transaction completed.
struct LocalCommitSavedNotPushedError: LocalizedError, Sendable {
    let commitSHA: String
    let message: String
    let trustError: GitLFSSSHHostKeyTrustError?

    var errorDescription: String? { message }
}

// MARK: - Result Types

struct LocalCloneResult: Sendable {
    let commitSHA: String
    let branch: String
    let fileCount: Int
    let lfsWarning: String?
    /// Set when the clone itself succeeded but Git LFS hydration is blocked
    /// on trusting an SSH host key. The trust dialog should offer a
    /// hydration-only retry instead of re-cloning the whole vault.
    let lfsTrustError: GitLFSSSHHostKeyTrustError?

    init(
        commitSHA: String,
        branch: String,
        fileCount: Int,
        lfsWarning: String? = nil,
        lfsTrustError: GitLFSSSHHostKeyTrustError? = nil
    ) {
        self.commitSHA = commitSHA
        self.branch = branch
        self.fileCount = fileCount
        self.lfsWarning = lfsWarning
        self.lfsTrustError = lfsTrustError
    }
}

enum PullPostUpdateAttention: Sendable, Equatable, LocalizedError {
    case lfsHydrationBlockedByLocalChanges(path: String)
    case lfsHydrationFailed(message: String)
    case lfsAuthenticationOrTrustRequired(message: String)
    case checkoutIncomplete(message: String)
    /// The branch is current, but files still hold their pre-update versions.
    case workingTreeNotUpdated(PendingCheckoutReport)
    /// The update landed, except for files that were also changed on this
    /// device; those keep the local version.
    case localEditsKept(paths: [String])
    case cancelledAfterUpdate

    var errorDescription: String? {
        switch self {
        case .lfsHydrationBlockedByLocalChanges:
            return String(localized: "Git updated, but a Git LFS file changed before hydration. Local bytes were preserved and need attention.")
        case .lfsHydrationFailed(let message):
            return String(localized: "Git updated, but Git LFS hydration failed and needs attention: \(message)")
        case .lfsAuthenticationOrTrustRequired(let message):
            return String(localized: "Git updated, but Git LFS authentication or trust needs attention: \(message)")
        case .checkoutIncomplete(let message):
            return String(localized: "Git references updated, but the working tree checkout needs attention. Concurrent local bytes were preserved: \(message)")
        case .workingTreeNotUpdated(let report):
            let count = report.stalePaths.count
            var text = count == 1
                ? String(localized: "1 file still has its version from before the last pull. Tap Finish Update to bring it up to date. Committing now would undo that incoming change.")
                : String(localized: "\(count) files still have their versions from before the last pull. Tap Finish Update to bring them up to date. Committing now would undo those incoming changes.")
            if !report.localEditPaths.isEmpty {
                text += " " + PullPostUpdateAttention.keptLocalSentence(report.localEditPaths)
            }
            return text
        case .localEditsKept(let paths):
            return String(localized: "Pulled the latest changes.") + " " + PullPostUpdateAttention.keptLocalSentence(paths)
        case .cancelledAfterUpdate:
            return String(localized: "Git updated before cancellation completed. Verify the working tree before the next sync.")
        }
    }

    static func keptLocalSentence(_ paths: [String]) -> String {
        let shown = paths.prefix(3).joined(separator: ", ")
        let more = paths.count > 3 ? String(localized: " and \(paths.count - 3) more") : ""
        return String(localized: "These files changed on this device and kept your version: \(shown)\(more)")
    }
}

struct LocalPullResult: Sendable {
    let updated: Bool
    let newCommitSHA: String
    let attention: PullPostUpdateAttention?

    init(updated: Bool, newCommitSHA: String, attention: PullPostUpdateAttention? = nil) {
        self.updated = updated
        self.newCommitSHA = newCommitSHA
        self.attention = attention
    }
}

struct LocalPushResult: Sendable {
    let commitSHA: String
}

struct LocalRepoInfo: Sendable {
    let branch: String
    let commitSHA: String
    let changeCount: Int
    let syncState: RepoSyncState
    let statusEntries: [GitStatusEntry]

    init(
        branch: String,
        commitSHA: String,
        changeCount: Int,
        syncState: RepoSyncState = .unknown,
        statusEntries: [GitStatusEntry] = []
    ) {
        self.branch = branch
        self.commitSHA = commitSHA
        self.changeCount = changeCount
        self.syncState = syncState
        self.statusEntries = statusEntries
    }
}

// MARK: - libgit2 Helpers

/// Get the last libgit2 error message.
private func git2ErrorMessage(fallback: String? = nil) -> String {
    if let err = git_error_last(), let message = err.pointee.message {
        let trimmed = String(cString: message).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed.lowercased() != "no error" {
            return trimmed
        }
    }

    if let fallback {
        let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
    }

    return String(localized: "Unknown git error")
}

/// The commit a direct reference points at. A symbolic reference (such as
/// `refs/remotes/origin/HEAD`) has no direct target, and force-unwrapping
/// `git_reference_target` for one crashed every pull (issue #111).
nonisolated private func directTarget(of reference: OpaquePointer?, name: String) throws -> UnsafePointer<git_oid> {
    guard let reference, let oid = git_reference_target(reference) else {
        throw LocalGitError.libgit2(String(localized: "Git reference '\(name)' does not point at a commit."))
    }
    return oid
}

/// Call a libgit2 function and throw if it returns an error code.
@discardableResult
private func git2Check(_ code: Int32, context: String = "", fallback: String? = nil) throws -> Int32 {
    guard code >= 0 else {
        let msg = git2ErrorMessage(fallback: fallback)
        let full = context.isEmpty ? msg : "\(context): \(msg)"
        throw LocalGitError.libgit2(full)
    }
    return code
}

/// Like `git2Check`, but preserves SSH host-key trust failures captured by the
/// transport callback instead of flattening them into a generic libgit2 error.
@discardableResult
private func git2TransportCheck(
    _ code: Int32,
    context: String = "",
    fallback: String? = nil,
    credentialContext: CredentialContext,
    wrapping: (String) -> LocalGitError
) throws -> Int32 {
    guard code >= 0 else {
        if credentialContext.cancellationSignal?.isCancelled == true {
            throw CancellationError()
        }
        if let sshHostKeyTrustError = credentialContext.sshHostKeyTrustError {
            throw LocalGitError.sshHostKeyTrustRequired(sshHostKeyTrustError)
        }
        if let refusal = credentialContext.refusal { throw refusal }
        let msg = credentialContext.callbackErrorMessage ?? git2ErrorMessage(fallback: fallback)
        let full = context.isEmpty ? msg : "\(context): \(msg)"
        if credentialContext.callbackErrorMessage != nil {
            throw LocalGitError.authenticationFailed(full)
        }
        throw wrapping(full)
    }
    return code
}

private struct GitSignatureIdentity {
    let name: String
    let email: String
}

private func validatedGitSignatureIdentity(authorName: String, authorEmail: String) throws -> GitSignatureIdentity {
    if let issue = GitIdentityValidation.controlCharacterIssue(authorName)
        ?? GitIdentityValidation.controlCharacterIssue(authorEmail) {
        throw LocalGitError.invalidAuthorIdentity(issue)
    }
    let name = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
    let email = authorEmail.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !name.isEmpty else {
        throw LocalGitError.invalidAuthorIdentity(String(localized: "Author Name is required."))
    }
    guard !email.isEmpty else {
        throw LocalGitError.invalidAuthorIdentity(String(localized: "Author Email is required."))
    }
    let forbiddenNameCharacters = CharacterSet(charactersIn: "<>\n\r")
    guard name.rangeOfCharacter(from: forbiddenNameCharacters) == nil else {
        throw LocalGitError.invalidAuthorIdentity(String(localized: "Author Name cannot contain line breaks or angle brackets."))
    }

    let forbiddenEmailCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>"))
    guard email.contains("@"), email.rangeOfCharacter(from: forbiddenEmailCharacters) == nil else {
        throw LocalGitError.invalidAuthorIdentity(String(localized: "Author Email must look like you@example.com."))
    }

    return GitSignatureIdentity(name: name, email: email)
}

private func createGitSignature(
    _ signature: inout UnsafeMutablePointer<git_signature>?,
    authorName: String,
    authorEmail: String
) throws {
    let identity = try validatedGitSignatureIdentity(authorName: authorName, authorEmail: authorEmail)
    guard git_signature_now(&signature, identity.name, identity.email) >= 0 else {
        throw LocalGitError.invalidAuthorIdentity(
            git2ErrorMessage(fallback: "Author Name or Author Email was rejected by Git.")
        )
    }
}

/// Convert a `git_oid` pointer to a 40-char hex string.
private func oidToHex(_ oid: UnsafePointer<git_oid>) -> String {
    // SHA-1 hex is 40 chars + null terminator
    let bufSize = 41
    let buf = UnsafeMutablePointer<CChar>.allocate(capacity: bufSize)
    defer { buf.deallocate() }
    git_oid_tostr(buf, bufSize, oid)
    return String(cString: buf)
}

/// Build a `git_strarray` from a single string. The caller must keep `cStr` alive.
private func makeStrarray(_ cStr: UnsafeMutablePointer<CChar>, into arr: inout git_strarray, storage: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
    storage.pointee = cStr
    arr.strings = storage
    arr.count = 1
}

// MARK: - Credential Callback

/// Lock-protected bridge from structured-concurrency cancellation into
/// synchronous libgit2 callbacks and detached mutation work.
nonisolated private final class LocalGitCancellationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var activeRemote: OpaquePointer?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func register(remote: OpaquePointer?) {
        guard let remote else { return }
        lock.lock()
        activeRemote = remote
        if cancelled { git_remote_stop(remote) }
        lock.unlock()
    }

    func unregister(remote: OpaquePointer?) {
        guard let remote else { return }
        lock.lock()
        if activeRemote == remote { activeRemote = nil }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if let activeRemote { git_remote_stop(activeRemote) }
        lock.unlock()
    }

    func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}

/// Owns Git's conventional `<index>.lock` for one cross-process critical
/// section. Well-behaved Git clients refuse index mutation while this file
/// exists. When a new index must be persisted, libgit2 serializes a copied
/// entry set to a private path; those bytes are fsynced into the held lock and
/// atomically renamed over the real index.
nonisolated private final class GitIndexFileLock {
    private let indexPath: String
    private let lockPath: String
    private var descriptor: Int32
    private var ownsLock = false
    private var prepared = false
    private var publishedRetainingLock = false
    private let journal: GitOwnLockJournal.Section?
    /// Set for `journalsItself` when the caller passed no section: this lock
    /// then journals itself, so a discard left behind by a killed run is
    /// recognized as this app's own (issue #180).
    private let ownJournal: GitOwnLockJournal.Section?

    /// Takes the lock, or throws `indexLocked` right away when another
    /// writer holds it. Use `acquire` to wait for it.
    ///
    /// - journal: the caller's locked section, which records this lock.
    /// - journalsItself: with no `journal`, record the lock in a section of
    ///   its own. Only for locks held long enough that a kill while holding
    ///   them is likely (discard). The stage, commit-check and push locks are
    ///   held for milliseconds; journaling them would create and delete
    ///   `gitsync-locks.json` in `.git` several times per sync, which a
    ///   synced vault folder turns into conflict copies. One of those left
    ///   behind is reported to the user like any unrecorded lock.
    /// - tryRecovery: if the lock is busy, clear this app's own stale locks
    ///   once and try again.
    init(
        index: OpaquePointer?,
        cancellationSignal: LocalGitCancellationSignal? = nil,
        journal: GitOwnLockJournal.Section? = nil,
        journalsItself: Bool = false,
        tryRecovery: Bool = true
    ) throws {
        guard let rawPath = git_index_path(index) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
        }
        indexPath = String(cString: rawPath)
        lockPath = indexPath + ".lock"
        descriptor = -1
        if journal == nil, journalsItself {
            // No recovery up front: the caller may already have loaded the
            // index, and the repository lease ran recovery when it was
            // granted. A busy lock gets one recovery attempt below instead.
            let own = GitOwnLockJournal.Section(
                gitDir: (indexPath as NSString).deletingLastPathComponent, recover: false
            )
            ownJournal = own
            self.journal = own
        } else {
            ownJournal = nil
            self.journal = journal
        }
        var vanishedRetries = 2
        var triedRecovery = !tryRecovery
        while true {
            try cancellationSignal?.checkCancellation()
            descriptor = lockPath.withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o666))
            }
            if descriptor >= 0 {
                ownsLock = true
                self.journal?.record(lockPath: lockPath)
                return
            }
            let openErrno = errno
            // Possibly a lock this app left behind in an earlier run (issue
            // #180): clear it once, as `lockRefsInNewTransaction` does. If that
            // swaps a retained old index back, a caller that read the index
            // earlier sees it changed and fails safely. The caller's own
            // section doesn't hold the recovery back (`excluding`).
            if openErrno == EEXIST, !triedRecovery {
                triedRecovery = true
                let gitDir = self.journal?.gitDir ?? (indexPath as NSString).deletingLastPathComponent
                if !GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir, excluding: self.journal).isEmpty { continue }
            }
            guard openErrno == EEXIST else {
                // Permission denied, read-only or provider-backed folder:
                // name the lock and the OS reason (issue #180).
                let reason = localizedLockFailureReason(errno: openErrno)
                throw LocalGitError.lockFileUnavailable(path: lockPath, existedSince: nil, reason: reason)
            }
            // Never remove an existing lock: it may belong to another app,
            // even if it looks abandoned. Released right after the failed
            // open: try again rather than report a lock that no longer exists.
            if vanishedRetries > 0, !gitLockFileExists(lockPath) {
                vanishedRetries -= 1
                continue
            }
            throw LocalGitError.indexLocked
        }
    }

    /// Takes the lock, waiting up to `waitTimeout` while another Git client
    /// holds it. Only explicit operations wait (discard, fast-forward). The
    /// wait suspends the task between attempts instead of sleeping its
    /// thread, so blocked syncs don't tie up Swift's shared task pool.
    static func acquire(
        index: OpaquePointer?,
        waitTimeout: TimeInterval,
        cancellationSignal: LocalGitCancellationSignal? = nil,
        journal: GitOwnLockJournal.Section? = nil,
        journalsItself: Bool = false
    ) async throws -> GitIndexFileLock {
        let deadline = ProcessInfo.processInfo.systemUptime + waitTimeout
        var firstAttempt = true
        while true {
            do {
                return try GitIndexFileLock(
                    index: index, cancellationSignal: cancellationSignal, journal: journal,
                    journalsItself: journalsItself, tryRecovery: firstAttempt
                )
            } catch LocalGitError.indexLocked {
                firstAttempt = false
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw LocalGitError.indexLocked }
                try await Task.sleep(nanoseconds: UInt64(min(0.05, remaining) * 1_000_000_000))
            }
        }
    }

    deinit { release() }

    func prepare(index source: OpaquePointer?) throws {
        let temporaryPath = indexPath + ".gitsync-" + UUID().uuidString
        defer { temporaryPath.withCString { _ = Darwin.unlink($0) } }

        var serialized: OpaquePointer?
        defer { if let serialized { git_index_free(serialized) } }
        try temporaryPath.withCString { path in
            try git2Check(git_index_open(&serialized, path), context: "Create guarded index snapshot")
        }
        try git2Check(
            git_index_set_version(serialized, git_index_version(source)),
            context: "Preserve index version"
        )
        let capabilities = git_index_caps(source)
        if capabilities >= 0 {
            try git2Check(
                git_index_set_caps(serialized, capabilities),
                context: "Preserve index capabilities"
            )
        }
        for position in 0..<git_index_entrycount(source) {
            guard let entry = git_index_get_byindex(source, position) else { continue }
            try git2Check(git_index_add(serialized, entry), context: "Copy guarded index entry")
        }
        try git2Check(git_index_write(serialized), context: "Serialize guarded index snapshot")

        let data = try Data(contentsOf: URL(fileURLWithPath: temporaryPath))
        guard Darwin.ftruncate(descriptor, 0) == 0,
              Darwin.lseek(descriptor, 0, SEEK_SET) >= 0 else {
            throw LocalGitError.commitFailed(
                String(localized: "Could not stage all local file changes before push.")
            )
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else {
                    throw LocalGitError.commitFailed(
                        String(localized: "Could not stage all local file changes before push.")
                    )
                }
                offset += written
            }
        }
        guard Darwin.fsync(descriptor) == 0 else {
            throw LocalGitError.commitFailed(
                String(localized: "Could not stage all local file changes before push.")
            )
        }
        prepared = true
    }

    func commitPreparedIndex() throws {
        guard prepared else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
        }
        closeDescriptor()
        let result = lockPath.withCString { lock in
            indexPath.withCString { index in Darwin.rename(lock, index) }
        }
        guard result == 0 else {
            throw LocalGitError.commitFailed(
                String(localized: "Could not stage all local file changes before push.")
            )
        }
        ownsLock = false
    }

    /// Atomically exchange the prepared lock file with the shared index. The
    /// old index remains at `<index>.lock`, so every conventional Git writer is
    /// still excluded while a related branch-ref transaction is committed.
    ///
    /// `refName` moves from `oldOID` to `newOID` in that transaction. The
    /// journal keeps both, so a run killed before the ref moved gets the old
    /// index swapped back instead of deleted (`GitOwnLockJournal`).
    func publishPreparedIndexRetainingLock(refName: String, oldOID: String, newOID: String) throws {
        guard prepared else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
        }
        closeDescriptor()
        // The prepared file becomes the live index and the old index takes
        // its place at the lock path. Journal both before swapping: a run
        // killed right after the swap must find an entry that recognizes the
        // old index, or it would be reported as a foreign lock and could be
        // deleted while the ref still names the old commit.
        let retainedIndex = GitOwnLockJournal.RetainedIndex(
            refName: refName, oldOID: oldOID, newOID: newOID,
            published: GitOwnLockJournal.FileIdentity(path: lockPath),
            retained: GitOwnLockJournal.FileIdentity(path: indexPath)
        )
        journal?.record(lockPath: lockPath, retainedIndex: retainedIndex)
        let result = lockPath.withCString { lock in
            indexPath.withCString { index in
                Darwin.renamex_np(lock, index, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else {
            throw LocalGitError.commitFailed(
                String(localized: "Could not publish the updated Git index.")
            )
        }
        publishedRetainingLock = true
        // Record the old index's own identity too, now that it is at the
        // lock path (the pre-swap entry already matches it via `retained`).
        journal?.record(lockPath: lockPath, retainedIndex: retainedIndex)
    }

    /// Call only after the paired ref transaction committed. From this point,
    /// release removes the old-index lock instead of swapping it back.
    @discardableResult
    func finalizePublishedIndex() -> Bool {
        publishedRetainingLock = false
        if ownsLock {
            let removed = lockPath.withCString { Darwin.unlink($0) == 0 || errno == ENOENT }
            if removed { ownsLock = false }
        }
        return !ownsLock
    }

    func release() {
        closeDescriptor()
        // `Section.end` also removes a lock file this section still owns
        // and leaves a retained old index journaled for recovery.
        defer { ownJournal?.end() }
        if ownsLock, publishedRetainingLock {
            let restored = lockPath.withCString { lock in
                indexPath.withCString { index in
                    Darwin.renamex_np(lock, index, UInt32(RENAME_SWAP)) == 0
                }
            }
            // If restoration fails, preserve the conventional lock rather than
            // exposing a known-incoherent repository to another writer.
            guard restored else { return }
            publishedRetainingLock = false
            // The lock path holds the originally recorded file again.
            journal?.record(lockPath: lockPath)
        }
        if ownsLock {
            let removed = lockPath.withCString { Darwin.unlink($0) == 0 || errno == ENOENT }
            if removed { ownsLock = false }
        }
    }

    private func closeDescriptor() {
        if descriptor >= 0 {
            _ = Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

// MARK: - Own lock journal (issue #180)

/// Records the Git lock files GitSync.md itself creates (ref locks for a
/// fast-forward or commit; the index lock for those and for discard, but not
/// the millisecond-long stage and push checks), so a lock left behind by this app can be told apart from one held
/// by another Git client.
///
/// Right after each ref or index lock is taken, an entry for it is written to
/// `<gitdir>/gitsync-locks.json` with the lock file's device, inode and birth
/// time, its path relative to the Git directory (so it survives iOS moving the
/// app's data container) and this install's ID (so a journal synced between
/// devices only ever loses entries from the device that wrote them). It can
/// only be written after the lock exists, because the entry identifies that
/// file. The entries are removed when the locked section ends.
/// If the app is killed in between (iOS terminating a suspended pull, a crash),
/// the next operation finds entries from a process that is gone and removes
/// exactly those lock files, and only while they are still the same files.
///
/// A lock file with no matching entry is never removed automatically: another
/// Git app may own it, so it is reported to the user instead
/// (`IndexLockRecoveryCard`). That includes a lock this app created but was
/// killed before recording, in the short window between taking it and writing
/// its entry.
nonisolated enum GitOwnLockJournal {
    static let fileName = "gitsync-locks.json"

    /// Identifies this process run. A new launch gets a new value even when
    /// the OS reuses the old pid.
    static let sessionID = UUID().uuidString

    /// Identifies this install of the app. A vault in iCloud Drive or another
    /// synced folder shares its journal between devices; entries from another
    /// install are never removed or rewritten here, because that device may
    /// still hold the lock.
    ///
    /// Kept in a file in Application Support that is excluded from backups,
    /// not in UserDefaults: a phone restored from another phone's backup must
    /// not inherit its ID, or the two would remove each other's entries.
    ///
    /// nil while the ID can't be loaded or saved. Nothing is journaled then:
    /// an entry under a one-off ID would look like another device's to every
    /// later launch and never be recovered. A nil result is not cached: a
    /// launch in the background before first unlock can't read the file yet,
    /// and once the phone is unlocked the next call loads the real ID, so
    /// this run can still recover the locks it left under that ID.
    static var installID: String? {
        installIDMutex.lock()
        defer { installIDMutex.unlock() }
        if let cachedInstallID { return cachedInstallID }
        cachedInstallID = loadInstallID()
        return cachedInstallID
    }

    private static let installIDMutex = NSLock()
    nonisolated(unsafe) private static var cachedInstallID: String?

    static func loadInstallID(
        directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> String? {
        guard let directory else { return nil }
        var url = directory.appendingPathComponent("gitsync-lock-install-id")
        do {
            let data = try Data(contentsOf: url)
            if let existing = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                return existing
            }
        } catch CocoaError.fileReadNoSuchFile {
            // First launch: create the ID below.
        } catch {
            // The file exists but can't be read right now (data protection
            // before first unlock, an I/O error). Never replace it: the
            // entries this install wrote under its ID must stay its own.
            // This launch journals nothing instead.
            return nil
        }
        let created = UUID().uuidString
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // An ID that isn't saved would differ on the next launch.
        guard (try? Data(created.utf8).write(to: url, options: .atomic)) != nil else { return nil }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return created
    }

    struct Entry: Codable, Equatable {
        let session: String
        /// Diagnostic only.
        let pid: Int32
        /// Relative to the Git directory (`HEAD.lock`, `refs/heads/main.lock`),
        /// so an entry still matches after iOS moves the app's data container.
        /// A lock outside the Git directory (a worktree's common directory),
        /// or an entry from an earlier build, holds an absolute path.
        let path: String
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int
        /// The install that wrote the entry. Missing only in entries from
        /// pre-release builds of the journal (or hand-made ones); those are
        /// treated as another install's, so no device removes a lock on the
        /// strength of an entry it can't prove it wrote.
        var installID: String? = nil
        /// Set when the lock file is the old index a fast-forward swapped out
        /// (`publishPreparedIndexRetainingLock`). Such a lock is never just
        /// deleted: see `retainedIndexPlan`.
        var retainedIndex: RetainedIndex? = nil
        /// When the entry was written (seconds since 1970). Used only to prune
        /// entries another install left for a lock file that is gone; missing
        /// in entries from earlier builds.
        var recordedAt: Double? = nil

        var isThisInstall: Bool {
            guard let installID, let own = GitOwnLockJournal.installID else { return false }
            return installID == own
        }

        var identity: FileIdentity {
            FileIdentity(device: device, inode: inode, birthSeconds: birthSeconds, birthNanoseconds: birthNanoseconds)
        }

        func absolutePath(gitDir: String) -> String {
            path.hasPrefix("/") ? path : gitDir + path
        }
    }

    /// Device, inode and birth time of a file: enough to tell whether a path
    /// still holds the very file seen earlier.
    struct FileIdentity: Codable, Equatable {
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(device: Int64, inode: UInt64, birthSeconds: Int, birthNanoseconds: Int) {
            self.device = device
            self.inode = inode
            self.birthSeconds = birthSeconds
            self.birthNanoseconds = birthNanoseconds
        }

        init?(path: String) {
            var info = stat()
            guard path.withCString({ Darwin.lstat($0, &info) }) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            birthSeconds = Int(info.st_birthtimespec.tv_sec)
            birthNanoseconds = Int(info.st_birthtimespec.tv_nsec)
        }
    }

    /// What a retained old index (`<index>.lock` after the publish swap)
    /// belongs to. While `refName` still points at `oldOID` the branch never
    /// moved, so the old index is swapped back into place; once it points at
    /// `newOID` the old index is obsolete and is deleted. Anything else is
    /// left for the user to resolve.
    struct RetainedIndex: Codable, Equatable {
        let refName: String
        let oldOID: String
        let newOID: String
        /// The index file published by the swap. The old index is only put
        /// back over that exact file. `nil` if it could not be read, in which
        /// case it is never put back automatically.
        let published: FileIdentity?
        /// The old index the swap moves to `<index>.lock`. The entry is
        /// written before the swap, while the lock path still holds the
        /// published file, so a run killed right after the swap leaves a
        /// lock file that matches this identity instead of the entry's own.
        /// Missing in entries from earlier builds.
        var retained: FileIdentity? = nil
    }

    private static let libgit2Initialized: Int32 = clibgit2_init()

    private static let mutex = NSLock()
    /// Locked sections currently open in this process, per Git directory.
    nonisolated(unsafe) private static var openSections: [String: Int] = [:]
    /// Lock files (absolute paths) that `recoverStaleLocks` tried and failed
    /// to remove in this run. `staleOwnLockPaths` leaves them out, so the
    /// status query shows them and the user can still remove them by hand.
    nonisolated(unsafe) private static var failedRecoveryPaths: Set<String> = []

    /// One locked critical section. Call `record` after each lock is taken
    /// and `end` once every lock is released. `end` also removes any recorded
    /// lock file that is still the one this section created: every lock is
    /// released by then, so one still present was leaked on an error path.
    final class Section {
        let gitDir: String
        /// Read by `recoverStaleLocks(excluding:)` under `mutex`.
        fileprivate var recorded: [Entry] = []
        fileprivate var ended = false

        /// By default also clears this app's own stale locks in `gitDir`
        /// first, so an earlier crashed run never blocks the section about to
        /// start. Pass `recover: false` where the caller may already have read
        /// the index (recovery can swap a retained old index back over it).
        init(gitDir: String, recover: Bool = true) {
            self.gitDir = Self.normalized(gitDir)
            if recover { GitOwnLockJournal.recoverStaleLocks(gitDir: self.gitDir) }
            GitOwnLockJournal.mutex.lock()
            GitOwnLockJournal.openSections[self.gitDir, default: 0] += 1
            GitOwnLockJournal.mutex.unlock()
        }

        deinit { end() }

        func record(lockPath rawLockPath: String, retainedIndex: RetainedIndex? = nil) {
            // The lock's folder in the same realpath'd form as `gitDir`, so
            // the entry is stored relative to it and its absolute path is the
            // key `recoverStaleLocks` uses for `failedRecoveryPaths`.
            let lockPath = Self.normalized((rawLockPath as NSString).deletingLastPathComponent)
                + (rawLockPath as NSString).lastPathComponent
            guard var entry = GitOwnLockJournal.entry(forLockAt: lockPath, gitDir: gitDir) else { return }
            entry.retainedIndex = retainedIndex
            GitOwnLockJournal.mutex.lock()
            defer { GitOwnLockJournal.mutex.unlock() }
            recorded.removeAll { $0.path == entry.path }
            recorded.append(entry)
            let absolutePath = entry.absolutePath(gitDir: gitDir)
            GitOwnLockJournal.failedRecoveryPaths.remove(absolutePath)
            guard var entries = GitOwnLockJournal.readEntries(gitDir: gitDir) else { return }
            entries.removeAll { $0.isThisInstall && $0.absolutePath(gitDir: gitDir) == absolutePath }
            entries.append(entry)
            GitOwnLockJournal.writeEntries(entries, gitDir: gitDir)
        }

        func end() {
            GitOwnLockJournal.mutex.lock()
            defer { GitOwnLockJournal.mutex.unlock() }
            guard !ended else { return }
            ended = true
            let remaining = (GitOwnLockJournal.openSections[gitDir] ?? 1) - 1
            GitOwnLockJournal.openSections[gitDir] = remaining > 0 ? remaining : nil
            guard !recorded.isEmpty else { return }
            var finished: [Entry] = []
            for entry in recorded {
                switch GitOwnLockJournal.match(entry, gitDir: gitDir) {
                case .none:
                    finished.append(entry)
                case .retainedOldIndex:
                    // A retained old index still at the lock path means swapping
                    // it back failed. Deleting it would lose the old index while
                    // the ref may still name the old commit, so its entry stays
                    // and `recoverStaleLocks` resolves it once this section is gone.
                    continue
                case .recorded:
                    // Our own lock file (for a fast-forward, the prepared index
                    // that was never swapped in): leaked on an error path.
                    entry.absolutePath(gitDir: gitDir).withCString { _ = Darwin.unlink($0) }
                    finished.append(entry)
                }
            }
            guard !finished.isEmpty,
                  var entries = GitOwnLockJournal.readEntries(gitDir: gitDir) else { return }
            // The entries this section wrote, plus older entries of this run for
            // the same paths that a failed journal write left behind. A live
            // entry another section of this process recorded for the same path
            // since still matches the file on disk, so it is kept.
            let finishedPaths = Set(finished.map(\.path))
            entries.removeAll { entry in
                if finished.contains(entry) { return true }
                return entry.session == GitOwnLockJournal.sessionID
                    && entry.isThisInstall
                    && finishedPaths.contains(entry.path)
                    && GitOwnLockJournal.match(entry, gitDir: gitDir) == .none
            }
            GitOwnLockJournal.writeEntries(entries, gitDir: gitDir)
        }

        /// `gitDir` with symlinks resolved by `realpath` and a trailing slash.
        /// libgit2 reports realpath'd paths (`/private/var/mobile/...` on a
        /// device), while a path built from the vault URL starts `/var/...`.
        /// The journal keys `openSections` and `failedRecoveryPaths` by these
        /// paths, so every caller must land on the same form. A directory
        /// that can't be resolved (missing) is kept as given.
        fileprivate static func normalized(_ gitDir: String) -> String {
            var resolved = gitDir
            if let raw = Darwin.realpath(gitDir, nil) {
                resolved = String(cString: raw)
                free(raw)
            }
            return resolved.hasSuffix("/") ? resolved : resolved + "/"
        }
    }

    /// Removes lock files this install left behind in `gitDir`: entries from
    /// an earlier run of the app, or from this run when it has no locked
    /// section open there (a leaked lock). A lock is removed only when it is
    /// still the very file that was recorded. Entries written by another
    /// device are left in the journal as they are, unless their lock file has
    /// been gone for over `foreignEntryRetention`. Returns the removed paths.
    ///
    /// Moves and deletes files, so call it only where no other in-process Git
    /// work can be reading the index: inside a locked section's setup, or
    /// under the repository lease. Status queries use `staleOwnLockPaths`.
    ///
    /// The identity check and the `unlink` are two steps. Another Git client
    /// that deleted this stale lock and created its own in the microseconds
    /// between them would lose its lock. That needs two writers on one vault
    /// at the same instant as a recovery, and no POSIX call removes a file only
    /// if it is still a given inode, so the window is accepted.
    ///
    /// `excluding` is the caller's own open section, for a retry after a busy
    /// lock inside it. That section doesn't count as open here, so a lock an
    /// earlier section of this run leaked can still be cleared; the locks it
    /// recorded itself are kept.
    @discardableResult
    static func recoverStaleLocks(gitDir rawGitDir: String, now: Date = Date(), excluding caller: Section? = nil) -> [String] {
        let gitDir = Section.normalized(rawGitDir)
        mutex.lock()
        defer { mutex.unlock() }
        guard let entries = readEntries(gitDir: gitDir, now: now), !entries.isEmpty else { return [] }
        let ownSection = caller.flatMap { $0.gitDir == gitDir && !$0.ended ? $0 : nil }
        let otherOpenSections = (openSections[gitDir] ?? 0) - (ownSection == nil ? 0 : 1)
        var kept: [Entry] = []
        var removed: [String] = []
        for entry in entries {
            if let ownSection, entry.isThisInstall,
               ownSection.recorded.contains(where: { $0.path == entry.path && $0.identity == entry.identity }) {
                kept.append(entry)
                continue
            }
            switch plan(for: entry, gitDir: gitDir, now: now, hasOpenSection: otherOpenSections > 0) {
            case .keep:
                kept.append(entry)
            case .drop:
                continue
            case .unlink:
                let path = entry.absolutePath(gitDir: gitDir)
                if path.withCString({ Darwin.unlink($0) == 0 || errno == ENOENT }) {
                    removed.append(path)
                    failedRecoveryPaths.remove(path)
                } else {
                    kept.append(entry)
                    failedRecoveryPaths.insert(path)
                }
            case .restoreOldIndex:
                let path = entry.absolutePath(gitDir: gitDir)
                let indexPath = String(path.dropLast(".lock".count))
                let restored = path.withCString { lock in
                    indexPath.withCString { index in Darwin.rename(lock, index) == 0 }
                }
                if restored {
                    removed.append(path)
                    failedRecoveryPaths.remove(path)
                } else {
                    kept.append(entry)
                    failedRecoveryPaths.insert(path)
                }
            }
        }
        if kept != entries { writeEntries(kept, gitDir: gitDir) }
        return removed
    }

    /// The lock files `recoverStaleLocks` would remove right now, without
    /// touching anything. Safe to call without the repository lease.
    /// Leaves out locks whose removal already failed in this run: recovery
    /// will not get further with them, so the user has to see them.
    static func staleOwnLockPaths(gitDir rawGitDir: String, now: Date = Date()) -> Set<String> {
        let gitDir = Section.normalized(rawGitDir)
        mutex.lock()
        defer { mutex.unlock() }
        guard let entries = readEntries(gitDir: gitDir, repairCorrupt: false) else { return [] }
        var paths: Set<String> = []
        for entry in entries {
            switch plan(for: entry, gitDir: gitDir, now: now, hasOpenSection: (openSections[gitDir] ?? 0) > 0) {
            case .unlink, .restoreOldIndex:
                let path = entry.absolutePath(gitDir: gitDir)
                if !failedRecoveryPaths.contains(path) { paths.insert(path) }
            case .keep, .drop: break
            }
        }
        return paths
    }

    /// How long an entry another install wrote is kept once its lock file is
    /// gone. Long enough that a journal synced ahead of its lock file (iCloud
    /// Drive) is not pruned before the lock arrives.
    static let foreignEntryRetention: TimeInterval = 24 * 60 * 60

    private enum RecoveryPlan { case keep, drop, unlink, restoreOldIndex }

    /// What recovery does with one journal entry. Caller holds `mutex`.
    /// `hasOpenSection`: a locked section of this run is open in `gitDir`.
    private static func plan(for entry: Entry, gitDir: String, now: Date, hasOpenSection: Bool) -> RecoveryPlan {
        let path = entry.absolutePath(gitDir: gitDir)
        guard entry.isThisInstall else {
            // Another device's entry: its lock may still be held there. Prune
            // it only once no lock file is left at that path for a long time
            // (a throwaway install ID, a restored backup, an old device).
            guard !gitLockFileExists(path) else { return .keep }
            // No install ID: written by a pre-release build, never by a
            // current one, so no lock file can be on its way. Its lock is gone.
            if entry.installID == nil { return .drop }
            guard let recordedAt = entry.recordedAt,
                  now.timeIntervalSince1970 - recordedAt > foreignEntryRetention else { return .keep }
            return .drop
        }
        // Only GitSync.md writes this journal and iOS runs one instance of
        // it, so an entry from another session of this install belongs to a
        // run that ended.
        guard entry.session != sessionID || !hasOpenSection else { return .keep }
        switch match(entry, gitDir: gitDir) {
        case .none:
            // Gone already, or a different file now that is not ours to remove.
            return .drop
        case .recorded:
            return .unlink
        case .retainedOldIndex:
            guard let retained = entry.retainedIndex else { return .keep }
            return retainedIndexPlan(lockPath: path, retained, gitDir: gitDir)
        }
    }

    /// Settles an old index a fast-forward left at `lockPath` after the
    /// publish swap.
    ///
    /// - Branch still at the old commit (killed or failed before the ref
    ///   moved): the old index goes back over the published one, so index and
    ///   HEAD agree again.
    /// - Branch at the new commit: the published index is right and the old
    ///   one is obsolete; it is deleted. An unfinished checkout is picked up
    ///   by `PendingCheckoutInspector` on the next pull.
    /// - Anything else (another writer moved the branch, the repository can't
    ///   be read, the live index was replaced): left alone, so the user sees
    ///   the lock instead of the app guessing.
    private static func retainedIndexPlan(lockPath: String, _ retained: RetainedIndex, gitDir: String) -> RecoveryPlan {
        guard lockPath.hasSuffix(".lock"),
              let target = referenceTarget(gitDir: gitDir, refName: retained.refName) else { return .keep }
        if target == retained.newOID { return .unlink }
        guard target == retained.oldOID,
              let published = retained.published else { return .keep }
        let indexPath = String(lockPath.dropLast(".lock".count))
        guard FileIdentity(path: indexPath) == published else { return .keep }
        return .restoreOldIndex
    }

    /// The commit `refName` points at, as hex, or nil if it can't be read.
    private static func referenceTarget(gitDir: String, refName: String) -> String? {
        _ = libgit2Initialized
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        guard git_repository_open_ext(&repo, gitDir, GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue, nil) == 0 else {
            return nil
        }
        var oid = git_oid()
        guard git_reference_name_to_id(&oid, repo, refName) == 0 else { return nil }
        return oidToHex(&oid)
    }

    enum FileMatch { case none, recorded, retainedOldIndex }

    /// Which file the entry's lock path holds now. `.recorded`: the very file
    /// that was recorded (for a fast-forward entry, the prepared index before
    /// it was swapped in). `.retainedOldIndex`: the old index the publish swap
    /// moved there. `.none`: no file, or a file this entry does not describe.
    fileprivate static func match(_ entry: Entry, gitDir: String) -> FileMatch {
        guard let current = FileIdentity(path: entry.absolutePath(gitDir: gitDir)) else { return .none }
        if let retained = entry.retainedIndex {
            if current == retained.published { return .recorded }
            // Entries from earlier builds have no `retained` and were only
            // written after the swap, so their own identity is the old index.
            if current == retained.retained || current == entry.identity { return .retainedOldIndex }
            return .none
        }
        return current == entry.identity ? .recorded : .none
    }

    fileprivate static func entry(forLockAt path: String, gitDir: String) -> Entry? {
        // Without an install ID, don't journal: an entry with none reads as
        // another install's, so it would never be recovered.
        guard let installID else { return nil }
        var info = stat()
        guard path.withCString({ Darwin.lstat($0, &info) }) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Entry(
            session: sessionID,
            pid: getpid(),
            path: path.hasPrefix(gitDir) ? String(path.dropFirst(gitDir.count)) : path,
            device: Int64(info.st_dev),
            inode: UInt64(info.st_ino),
            birthSeconds: Int(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int(info.st_birthtimespec.tv_nsec),
            installID: installID,
            recordedAt: Date().timeIntervalSince1970
        )
    }

    private static func journalPath(gitDir: String) -> String { gitDir + fileName }

    /// How long a journal that can't be decoded is left alone before it is
    /// moved aside. Long enough for iCloud Drive to finish syncing it.
    static let corruptJournalGracePeriod: TimeInterval = 10 * 60

    /// The journal's entries: `[]` when there is no journal, `nil` when one
    /// exists but cannot be decoded (half-synced by iCloud, or written by a
    /// newer build). A `nil` journal is not rewritten, so entries other
    /// devices wrote are not lost while it may still be mid-sync. With
    /// `repairCorrupt`, one still undecodable after
    /// `corruptJournalGracePeriod` is renamed to `<journal>.corrupt` and `[]`
    /// is returned, so automatic recovery doesn't stay off in that vault.
    private static func readEntries(gitDir: String, repairCorrupt: Bool = true, now: Date = Date()) -> [Entry]? {
        let path = journalPath(gitDir: gitDir)
        if let data = FileManager.default.contents(atPath: path),
           let entries = try? JSONDecoder().decode([Entry].self, from: data) {
            return entries
        }
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        guard repairCorrupt,
              let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
              now.timeIntervalSince(modified) > corruptJournalGracePeriod else { return nil }
        let renamed = path.withCString { from in
            (path + ".corrupt").withCString { to in Darwin.rename(from, to) == 0 }
        }
        return renamed ? [] : nil
    }

    private static func writeEntries(_ entries: [Entry], gitDir: String) {
        let path = journalPath(gitDir: gitDir)
        if entries.isEmpty {
            path.withCString { _ = Darwin.unlink($0) }
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// How long a fast-forward or commit waits for a ref lock another Git
/// operation holds before reporting it (issue #180).
nonisolated private let gitRefLockWaitTimeout: TimeInterval = 3

/// Full path of the lock file libgit2 creates for `refName`. Per-worktree refs
/// such as `HEAD` live in the repository's own Git directory; shared refs
/// (`refs/heads/…`) live in the common directory a `.git` file may point to.
nonisolated private func gitRefLockPath(repo: OpaquePointer?, refName: String) -> String {
    let perWorktree = refName == "HEAD" || !refName.hasPrefix("refs/")
    let raw = perWorktree ? git_repository_path(repo) : git_repository_commondir(repo)
    var dir = raw.map { String(cString: $0) } ?? ""
    if !dir.isEmpty, !dir.hasSuffix("/") { dir += "/" }
    return dir + refName + ".lock"
}

nonisolated private func gitRepositoryDirectory(_ repo: OpaquePointer?) -> String {
    guard let raw = git_repository_path(repo) else { return "" }
    let path = String(cString: raw)
    return path.hasSuffix("/") ? path : path + "/"
}

/// A localized reason for an OS error while creating a lock file, so the
/// "Could not lock …" alert is not half English. Uncommon errors fall back
/// to the system's text.
nonisolated func localizedLockFailureReason(errno code: Int32) -> String {
    switch code {
    case EACCES, EPERM:
        return String(localized: "GitSync.md doesn't have permission to write in this folder.")
    case EROFS:
        return String(localized: "This folder is read-only.")
    case ENOSPC, EDQUOT:
        return String(localized: "There isn't enough storage left on this device.")
    default:
        return String(cString: strerror(code))
    }
}

/// The error for a lock file another writer holds. Reports when the file was
/// created; if it can no longer be read (it was just released), no date is
/// claimed and `reason` is shown instead.
nonisolated func gitHeldLockError(path: String, reason: String, now: Date = Date()) -> LocalGitError {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    let created = (attributes?[.creationDate] ?? attributes?[.modificationDate]) as? Date
    // A lock synced from a device with a fast clock can carry a future date;
    // never say it was created "in 3 minutes".
    return LocalGitError.lockFileUnavailable(path: path, existedSince: created.map { min($0, now) }, reason: reason)
}

nonisolated func gitLockFileExists(_ path: String) -> Bool {
    var info = stat()
    return path.withCString { Darwin.lstat($0, &info) } == 0
}

/// libgit2's lock error with the full lock path shortened to the `.git`
/// folder on, like the rest of the alert (`displayLockPath`).
nonisolated func gitLockMessageForDisplay(_ message: String, lockPath: String) -> String {
    message.replacingOccurrences(of: lockPath, with: LocalGitError.displayLockPath(lockPath))
}

/// Creates a ref transaction in `transaction` and locks `refNames` in it, in
/// order. A lock this app left behind in an earlier run is removed
/// (`GitOwnLockJournal`). A lock held by another operation is retried until
/// `deadline`; between attempts the transaction is freed, so no lock taken so
/// far (`HEAD.lock` while the branch lock is busy) blocks other Git clients
/// during the wait. Anything else fails with the full lock path and the
/// reason instead of libgit2's bare "failed to lock file".
///
/// The wait suspends the task between attempts rather than sleeping its
/// thread, so a blocked operation doesn't hold one of Swift's shared
/// task-pool threads.
nonisolated private func lockRefsInNewTransaction(
    _ transaction: inout OpaquePointer?,
    repo: OpaquePointer?,
    refNames: [String],
    context: String,
    journal: GitOwnLockJournal.Section?,
    deadline: TimeInterval,
    cancellationSignal: LocalGitCancellationSignal? = nil
) async throws {
    var triedRecovery = false
    var vanishedRetries = 2
    while true {
        try cancellationSignal?.checkCancellation()
        if let held = transaction {
            git_transaction_free(held)
            transaction = nil
        }
        try git2Check(git_transaction_new(&transaction, repo), context: context)
        var busyLockPath: String?
        var lockedPaths: [String] = []
        for refName in refNames {
            if let lockPath = try lockRefForTransaction(transaction, repo: repo, refName: refName) {
                busyLockPath = lockPath
                break
            }
            lockedPaths.append(gitRefLockPath(repo: repo, refName: refName))
        }
        guard let busyLockPath else {
            // Journal once every ref is locked, not per attempt: an attempt
            // that hits a busy lock releases what it took, so recording those
            // would rewrite the journal every 100 ms of the wait (churn that
            // a synced `.git` folder turns into conflict copies).
            for lockPath in lockedPaths { journal?.record(lockPath: lockPath) }
            return
        }
        // Release every lock this attempt took before waiting or retrying.
        if let held = transaction {
            git_transaction_free(held)
            transaction = nil
        }
        if !triedRecovery {
            triedRecovery = true
            let removed = GitOwnLockJournal.recoverStaleLocks(gitDir: gitRepositoryDirectory(repo), excluding: journal)
            if !removed.isEmpty { continue }
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else {
            // Released just as the wait ran out: try again rather than
            // report a lock that no longer exists.
            if vanishedRetries > 0, !gitLockFileExists(busyLockPath) {
                vanishedRetries -= 1
                continue
            }
            throw gitHeldLockError(
                path: busyLockPath,
                // Shown only when the lock was released after the wait gave
                // up (`gitHeldLockError`), so don't claim it is still held.
                reason: String(localized: "The lock was released while waiting. Try again.")
            )
        }
        try await Task.sleep(nanoseconds: UInt64(min(0.1, remaining) * 1_000_000_000))
    }
}

/// `lockRefsInNewTransaction` without cancellation, for unit tests.
nonisolated func lockRefsInNewTransactionForTesting(
    _ transaction: inout OpaquePointer?,
    repo: OpaquePointer?,
    refNames: [String],
    journal: GitOwnLockJournal.Section? = nil,
    deadline: TimeInterval
) async throws {
    try await lockRefsInNewTransaction(&transaction, repo: repo, refNames: refNames, context: "Create ref transaction",
                                       journal: journal, deadline: deadline)
}

/// One attempt to lock `refName` in `transaction`. Returns nil once locked,
/// or the lock path when another writer holds it (`GIT_ELOCKED`). Any other
/// failure throws.
nonisolated private func lockRefForTransaction(
    _ transaction: OpaquePointer?,
    repo: OpaquePointer?,
    refName: String
) throws -> String? {
    let lockPath = gitRefLockPath(repo: repo, refName: refName)
    errno = 0
    let code = git_transaction_lock_ref(transaction, refName)
    let osErrno = errno
    if code >= 0 { return nil }
    if code == GIT_ELOCKED.rawValue { return lockPath }
    let message = git2ErrorMessage()
    // Lock-file creation failed for an OS reason (permission denied,
    // read-only folder): name the lock. Anything else (invalid ref
    // name, unreadable ref database) is not about locks at all.
    let gitError = git_error_last()?.pointee
    if gitError?.klass == Int32(GIT_ERROR_OS.rawValue) {
        // libgit2 formats an OS error with strerror() at the failing
        // call; errno itself may have been changed by later libc calls.
        // Trust it only when it matches the text libgit2 recorded.
        let osText = osErrno != 0 ? String(cString: strerror(osErrno)) : ""
        let reason = !osText.isEmpty && message.hasSuffix(osText)
            ? localizedLockFailureReason(errno: osErrno)
            : gitLockMessageForDisplay(message, lockPath: lockPath)
        throw LocalGitError.lockFileUnavailable(path: lockPath, existedSince: nil, reason: reason)
    }
    throw LocalGitError.libgit2("Lock \(refName): \(message)")
}

/// Context passed through libgit2's credential callback payload.
private class CredentialContext {
    let credentials: GitRemoteCredentials
    /// Address being connected to; SSH host keys are checked for its host.
    var remoteURL: String?
    let hostKeyTrustStore: any GitLFSSSHHostKeyTrustStore
    let cancellationSignal: LocalGitCancellationSignal?
    var didAttemptUsername = false
    var didAttemptUserPass = false
    var didAttemptSSHKey = false
    var didAttemptDefault = false
    /// Working-directory path used to route transfer progress to observers
    /// (`GitTransferProgressCenter`). Nil disables progress reporting.
    var progressPath: String?
    private(set) var callbackErrorMessage: String?
    private(set) var sshHostKeyTrustError: GitLFSSSHHostKeyTrustError?
    /// Set when a server asked for credentials that aren't meant for it.
    private(set) var refusal: LocalGitError?
    /// Whether the user's approval of a separate push server applies.
    var allowsApprovedPushEndpoint: Bool { false }

    init(
        credentials: GitRemoteCredentials,
        remoteURL: String? = nil,
        hostKeyTrustStore: any GitLFSSSHHostKeyTrustStore = GitLFSSSHHostKeyFileTrustStore.default,
        cancellationSignal: LocalGitCancellationSignal? = nil
    ) {
        self.credentials = credentials
        self.remoteURL = remoteURL
        self.hostKeyTrustStore = hostKeyTrustStore
        self.cancellationSignal = cancellationSignal
    }

    func resetAttempts() {
        didAttemptUsername = false
        didAttemptUserPass = false
        didAttemptSSHKey = false
        didAttemptDefault = false
        callbackErrorMessage = nil
        sshHostKeyTrustError = nil
        refusal = nil
    }

    func recordCallbackError(_ message: String) {
        callbackErrorMessage = message
    }

    func recordSSHHostKeyTrustError(_ error: GitLFSSSHHostKeyTrustError) {
        sshHostKeyTrustError = error
        callbackErrorMessage = error.localizedDescription
    }

    /// With credentials saved, redirects stay on the remote's own host:
    /// libgit2 reports the original address to the credential callback, so a
    /// redirected server could not be told apart there.
    var redirectPolicy: git_remote_redirect_t {
        credentials.method == .none ? git_remote_redirect_t(rawValue: 0) : GIT_REMOTE_REDIRECT_NONE
    }

    func refuse(address: String) -> Int32 {
        let shown = GitRemoteEndpoint(address)?.description ?? String(localized: "an address that can't be read")
        // An approved push server still never gets the GitHub token.
        let error: LocalGitError = credentials.method == .gitHubPAT && allowsApprovedPushEndpoint
            && credentials.approvedPushEndpoint == shown
            ? .gitHubTokenNotAllowed(shown) : .remoteServerNotApproved(shown)
        refusal = error
        return failCredential(error.localizedDescription)
    }

    func failCredential(_ message: String) -> Int32 {
        recordCallbackError(message)
        return GIT_EUSER.rawValue
    }
}

private func credentialMethodDescription(_ method: GitAuthMethod) -> String {
    switch method {
    case .gitHubPAT:
        return String(localized: "GitHub token")
    case .none:
        return String(localized: "no credentials")
    case .httpsToken:
        return String(localized: "HTTPS username/token")
    case .sshKey:
        return String(localized: "SSH key")
    }
}

private func credentialTypesDescription(_ allowedTypes: UInt32) -> String {
    var names: [String] = []
    if allowedTypes & GIT_CREDENTIAL_USERNAME.rawValue != 0 { names.append(String(localized: "username")) }
    if allowedTypes & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0 { names.append(String(localized: "username/password")) }
    if allowedTypes & GIT_CREDENTIAL_SSH_KEY.rawValue != 0 || allowedTypes & GIT_CREDENTIAL_SSH_MEMORY.rawValue != 0 { names.append(String(localized: "SSH key")) }
    if allowedTypes & GIT_CREDENTIAL_DEFAULT.rawValue != 0 { names.append(String(localized: "default system credentials")) }
    return names.isEmpty ? String(localized: "credentials") : names.joined(separator: ", ")
}

private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
    guard let string, !string.isEmpty else { return body(nil) }
    return string.withCString { body($0) }
}

private func preferredUsername(from ctx: CredentialContext, usernameFromURL: UnsafePointer<CChar>?) -> String {
    let configured = ctx.credentials.username.trimmingCharacters(in: .whitespacesAndNewlines)
    if !configured.isEmpty { return configured }
    if let usernameFromURL { return String(cString: usernameFromURL) }
    if ctx.credentials.method == .sshKey { return "git" }
    if ctx.credentials.method == .gitHubPAT { return "x-access-token" }
    return ""
}

private func acquireCredential(
    cred: UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?,
    url: UnsafePointer<CChar>?,
    usernameFromURL: UnsafePointer<CChar>?,
    allowedTypes: UInt32,
    context ctx: CredentialContext
) -> Int32 {
    let credentials = ctx.credentials
    if credentials.method != .none {
        // Before anything is sent, usernames included.
        let address = url.map { String(cString: $0) } ?? ""
        guard credentials.mayAuthenticate(to: address, forPush: ctx.allowsApprovedPushEndpoint) else {
            return ctx.refuse(address: address)
        }
    }
    let username = preferredUsername(from: ctx, usernameFromURL: usernameFromURL)
    let requestedCredentials = credentialTypesDescription(allowedTypes)

    if allowedTypes & GIT_CREDENTIAL_USERNAME.rawValue != 0, usernameFromURL == nil, !username.isEmpty {
        if ctx.didAttemptUsername {
            return ctx.failCredential(String(localized: "The remote rejected the username '\(username)'. Check the repository credentials."))
        }
        ctx.didAttemptUsername = true
        let code = git_credential_username_new(cred, username)
        if code < 0 {
            ctx.recordCallbackError(git2ErrorMessage(fallback: String(localized: "Could not create username credentials for '\(username)'.")))
        }
        return code
    }

    if allowedTypes & GIT_CREDENTIAL_SSH_MEMORY.rawValue != 0 || allowedTypes & GIT_CREDENTIAL_SSH_KEY.rawValue != 0 {
        guard credentials.method == .sshKey else {
            return ctx.failCredential(String(localized: "The remote requested SSH credentials, but this repository is configured for \(credentialMethodDescription(credentials.method))."))
        }
        guard !credentials.privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ctx.failCredential(String(localized: "The remote requested an SSH key, but no private key is saved for this repository."))
        }
        guard !username.isEmpty else {
            return ctx.failCredential(String(localized: "The remote requested an SSH key, but no SSH username is configured."))
        }
        if ctx.didAttemptSSHKey {
            return ctx.failCredential(String(localized: "The remote rejected the saved SSH key. Check that the key has access to this repository and that the passphrase is correct."))
        }
        ctx.didAttemptSSHKey = true

        // `libssh2_userauth_publickey_frommemory` accepts a nil public key and
        // derives it from the private key. Prefer that path because Forgejo and
        // OpenSSH commonly expose public keys in authorized_keys format
        // (`ecdsa-sha2-nistp256 AAAA... comment`), while libssh2's memory API
        // can treat that text as malformed key material and the server rejects
        // authentication before it ever checks the private-key signature.
        let passphrase = credentials.passphrase.isEmpty ? nil : credentials.passphrase

        let code = username.withCString { usernameC in
            credentials.privateKey.withCString { privateKeyC in
                withOptionalCString(passphrase) { passphraseC in
                    git_credential_ssh_key_memory_new(
                        cred,
                        usernameC,
                        nil,
                        privateKeyC,
                        passphraseC
                    )
                }
            }
        }
        if code < 0 {
            ctx.recordCallbackError(git2ErrorMessage(fallback: String(localized: "Could not load the saved SSH key. Check the key format and passphrase.")))
        }
        return code
    }

    if allowedTypes & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0 {
        guard credentials.method == .gitHubPAT || credentials.method == .httpsToken else {
            return ctx.failCredential(String(localized: "The remote requested HTTPS username/password credentials, but this repository is configured for \(credentialMethodDescription(credentials.method))."))
        }
        guard !credentials.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if credentials.method == .gitHubPAT {
                return ctx.failCredential(String(localized: "GitHub authentication is selected, but no GitHub token is saved. Sign in again or reconnect GitHub."))
            }
            return ctx.failCredential(String(localized: "The remote requested HTTPS credentials, but no token or password is saved for this repository."))
        }
        if ctx.didAttemptUserPass {
            return ctx.failCredential(String(localized: "The remote rejected the saved token/password. Check that it has access to this repository."))
        }
        ctx.didAttemptUserPass = true

        let effectiveUsername = username.isEmpty ? "x-access-token" : username
        let code = git_credential_userpass_plaintext_new(cred, effectiveUsername, credentials.password)
        if code < 0 {
            ctx.recordCallbackError(git2ErrorMessage(fallback: String(localized: "Could not create HTTPS credentials.")))
        }
        return code
    }

    if allowedTypes & GIT_CREDENTIAL_DEFAULT.rawValue != 0 {
        if ctx.didAttemptDefault {
            return ctx.failCredential(String(localized: "The remote rejected the default system credentials."))
        }
        ctx.didAttemptDefault = true
        let code = git_credential_default_new(cred)
        if code < 0 {
            ctx.recordCallbackError(git2ErrorMessage(fallback: String(localized: "Could not load default system credentials.")))
        }
        return code
    }

    if credentials.method == .none {
        return ctx.failCredential(String(localized: "The remote requested authentication (\(requestedCredentials)), but no credentials are configured for this repository."))
    }
    return ctx.failCredential(String(localized: "The remote requested \(requestedCredentials), but the saved \(credentialMethodDescription(credentials.method)) credentials are not compatible."))
}

/// libgit2 credential callback for HTTPS/PAT and SSH-key authentication.
nonisolated private func credentialCallback(
    cred: UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?,
    url: UnsafePointer<CChar>?,
    usernameFromURL: UnsafePointer<CChar>?,
    allowedTypes: UInt32,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<CredentialContext>.fromOpaque(payload).takeUnretainedValue()
    guard ctx.cancellationSignal?.isCancelled != true else { return GIT_EUSER.rawValue }
    return acquireCredential(
        cred: cred,
        url: url,
        usernameFromURL: usernameFromURL,
        allowedTypes: allowedTypes,
        context: ctx
    )
}

nonisolated private func sshSHA256Fingerprint(from cert: UnsafeMutablePointer<git_cert>) -> String? {
    let hostKey = UnsafeMutableRawPointer(cert).assumingMemoryBound(to: git_cert_hostkey.self).pointee
    guard hostKey.type.rawValue & GIT_CERT_SSH_SHA256.rawValue != 0 else { return nil }

    let digest = withUnsafeBytes(of: hostKey.hash_sha256) { bytes in
        Data(bytes.prefix(32))
    }
    let base64 = digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    return "SHA256:\(base64)"
}

nonisolated private func sshHostKeyAlgorithmName(from cert: UnsafeMutablePointer<git_cert>) -> String {
    let hostKey = UnsafeMutableRawPointer(cert).assumingMemoryBound(to: git_cert_hostkey.self).pointee
    guard hostKey.type.rawValue & GIT_CERT_SSH_RAW.rawValue != 0,
          let name = GitLFSSSHHostKeyAlgorithm.name(forLibGit2RawType: hostKey.raw_type) else {
        return GitLFSSSHHostKeyAlgorithm.unknown
    }
    return name
}

nonisolated private func sshHostAndPort(for callbackHost: String, remoteURL: String?) -> (host: String, port: Int) {
    if let remoteURL,
       let remote = GitRemoteURL.parse(remoteURL),
       remote.isSSH,
       let host = remote.host,
       !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return (GitLFSSSHHostKeyFileTrustStore.normalizeHost(host), remote.sshPort ?? 22)
    }
    return (GitLFSSSHHostKeyFileTrustStore.normalizeHost(callbackHost), 22)
}

/// Host-key/certificate callback. HTTPS keeps libgit2's platform certificate
/// validation. SSH remotes are pinned through GitSync.md's known-hosts store:
/// first use is blocked until the user explicitly trusts the displayed
/// SHA-256 host-key fingerprint, and later key changes are rejected.
nonisolated private func certificateCheckCallback(
    cert: UnsafeMutablePointer<git_cert>?,
    valid: Int32,
    host: UnsafePointer<CChar>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    let hostName = host.map { String(cString: $0) } ?? String(localized: "the remote host")
    guard let payload, let cert else { return GIT_ECERTIFICATE.rawValue }

    let ctx = Unmanaged<CredentialContext>.fromOpaque(payload).takeUnretainedValue()
    guard ctx.cancellationSignal?.isCancelled != true else { return GIT_EUSER.rawValue }
    if cert.pointee.cert_type == GIT_CERT_HOSTKEY_LIBSSH2 {
        guard ctx.credentials.method == .sshKey else {
            ctx.recordCallbackError(String(localized: "SSH host key verification failed for \(hostName). Configure this repository with SSH key credentials or use HTTPS."))
            return GIT_ECERTIFICATE.rawValue
        }
        guard let fingerprint = sshSHA256Fingerprint(from: cert) else {
            ctx.recordCallbackError(String(localized: "SSH host key verification failed for \(hostName). The server did not provide a SHA-256 host-key fingerprint."))
            return GIT_ECERTIFICATE.rawValue
        }

        let (trustedHost, trustedPort) = sshHostAndPort(for: hostName, remoteURL: ctx.remoteURL)
        do {
            try ctx.hostKeyTrustStore.validate(
                algorithm: sshHostKeyAlgorithmName(from: cert),
                fingerprint: fingerprint,
                host: trustedHost,
                port: trustedPort
            )
            return 0
        } catch let error as GitLFSSSHHostKeyTrustError {
            ctx.recordSSHHostKeyTrustError(error)
            return GIT_ECERTIFICATE.rawValue
        } catch {
            ctx.recordCallbackError(error.localizedDescription)
            return GIT_ECERTIFICATE.rawValue
        }
    }

    if valid != 0 { return 0 }
    ctx.recordCallbackError(String(localized: "TLS certificate verification failed for \(hostName). Check your network or the remote's certificate."))
    return GIT_ECERTIFICATE.rawValue
}

/// libgit2 invokes these callbacks during network transfer and immediately
/// before updating each remote-tracking ref. Returning a nonzero value aborts
/// the fetch; `git2TransportCheck` then restores `CancellationError` rather
/// than misclassifying the callback abort as authentication failure.
nonisolated private func transferProgressCallback(
    stats: UnsafePointer<git_indexer_progress>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<CredentialContext>.fromOpaque(payload).takeUnretainedValue()
    if let stats = stats?.pointee, ctx.progressPath != nil {
        GitTransferProgressCenter.shared.report(path: ctx.progressPath, .fetchProgress(
            receivedObjects: Int(stats.received_objects),
            totalObjects: Int(stats.total_objects),
            indexedObjects: Int(stats.indexed_objects),
            receivedBytes: Int(stats.received_bytes)
        ))
    }
    return ctx.cancellationSignal?.isCancelled == true ? GIT_EUSER.rawValue : 0
}

nonisolated private func updateTipsCallback(
    refname: UnsafePointer<CChar>?,
    oldOID: UnsafePointer<git_oid>?,
    newOID: UnsafePointer<git_oid>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<CredentialContext>.fromOpaque(payload).takeUnretainedValue()
    return ctx.cancellationSignal?.isCancelled == true ? GIT_EUSER.rawValue : 0
}

// MARK: - Push Callbacks

/// Context for push operations — combines credentials with per-ref rejection tracking.
///
/// `git_remote_push` returns 0 on network success even when the remote rejects
/// individual refs (non-fast-forward, protected branch, pre-receive hook). The
/// only way to detect those rejections is via the `push_update_reference`
/// callback, which is called once per ref with a non-nil `status` string when
/// that ref was rejected.
private final class PushContext: CredentialContext {
    var rejectedRefs: [(refname: String, reason: String)] = []
    var acceptedRefs: Set<String> = []
    var expectedDestinationRef: String?
    var expectedRemoteOID: git_oid?
    var expectedLocalOID: git_oid?
    var negotiationValidated = false
    override var allowsApprovedPushEndpoint: Bool { true }

    /// libgit2's local (file://) transport reports `bytes` from a
    /// `git_indexer_progress` whose `received_bytes` starts uninitialised
    /// (packbuilder write), so a 17-byte push could read as "4.77 GB".
    /// Only smart (network) transports report a trustworthy byte count.
    var reportsReliablePushBytes: Bool {
        guard let url = remoteURL?.trimmingCharacters(in: .whitespaces).lowercased(), !url.isEmpty else { return true }
        return !(url.hasPrefix("file:") || url.hasPrefix("/") || url.hasPrefix(".") || url.hasPrefix("~"))
    }
}

/// Byte count safe to show for a push sample: zero (hidden) when the
/// transport's value is untrustworthy or implausible.
nonisolated func sanitizedPushBytes(_ bytes: Int, reliable: Bool) -> Int {
    guard reliable, bytes > 0, bytes < (1 << 40) else { return 0 }
    return bytes
}

nonisolated private func pushCredentialCallback(
    cred: UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?,
    url: UnsafePointer<CChar>?,
    usernameFromURL: UnsafePointer<CChar>?,
    allowedTypes: UInt32,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<PushContext>.fromOpaque(payload).takeUnretainedValue()
    guard ctx.cancellationSignal?.isCancelled != true else { return GIT_EUSER.rawValue }
    return acquireCredential(
        cred: cred,
        url: url,
        usernameFromURL: usernameFromURL,
        allowedTypes: allowedTypes,
        context: ctx
    )
}

nonisolated private func pushTransferProgressCallback(
    current: UInt32,
    total: UInt32,
    bytes: Int,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<PushContext>.fromOpaque(payload).takeUnretainedValue()
    if ctx.progressPath != nil {
        GitTransferProgressCenter.shared.report(
            path: ctx.progressPath,
            .pushProgress(current: Int(current), total: Int(total),
                          bytes: sanitizedPushBytes(bytes, reliable: ctx.reportsReliablePushBytes))
        )
    }
    return ctx.cancellationSignal?.isCancelled == true ? GIT_EUSER.rawValue : 0
}

nonisolated private func pushNegotiationCallback(
    updates: UnsafeMutablePointer<UnsafePointer<git_push_update>?>?,
    count: Int,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return GIT_EUSER.rawValue }
    let ctx = Unmanaged<PushContext>.fromOpaque(payload).takeUnretainedValue()
    guard ctx.cancellationSignal?.isCancelled != true else { return GIT_EUSER.rawValue }
    guard count == 1,
          let update = updates?[0]?.pointee,
          let expectedRef = ctx.expectedDestinationRef,
          let destination = update.dst_refname,
          String(cString: destination) == expectedRef else {
        ctx.recordCallbackError(String(localized: "The remote branch changed before push. Publication was stopped."))
        return GIT_EUSER.rawValue
    }

    var advertisedLocal = update.dst
    if var expectedLocal = ctx.expectedLocalOID,
       git_oid_equal(&advertisedLocal, &expectedLocal) == 0 {
        ctx.recordCallbackError(String(localized: "The local branch changed before push. Publication was stopped."))
        return GIT_EUSER.rawValue
    }
    var advertisedRemote = update.src
    if var expectedRemote = ctx.expectedRemoteOID,
       git_oid_equal(&advertisedRemote, &expectedRemote) == 0 {
        ctx.recordCallbackError(String(localized: "The remote branch changed before push. Publication was stopped."))
        return GIT_EUSER.rawValue
    }

    ctx.negotiationValidated = true
    GitTransferProgressCenter.shared.report(path: ctx.progressPath, .remoteChecked)
    return 0
}

nonisolated private func pushUpdateReferenceCallback(
    refname: UnsafePointer<CChar>?,
    status: UnsafePointer<CChar>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload else { return 0 }
    let ctx = Unmanaged<PushContext>.fromOpaque(payload).takeUnretainedValue()
    let refnameString = refname.map { String(cString: $0) } ?? "(unknown)"

    // A non-nil status means the remote rejected this ref update. A nil status
    // is the authoritative acknowledgement that this ref was accepted; once
    // observed, later cancellation must not rewrite publication as failure.
    if let status {
        ctx.rejectedRefs.append((refname: refnameString, reason: String(cString: status)))
    } else {
        ctx.acceptedRefs.insert(refnameString)
        GitTransferProgressCenter.shared.report(path: ctx.progressPath, .pushAccepted)
    }
    return 0
}

private final class DiffPrintCollector {
    var output: String = ""
}

nonisolated private func diffPrintCallback(
    delta: UnsafePointer<git_diff_delta>?,
    hunk: UnsafePointer<git_diff_hunk>?,
    line: UnsafePointer<git_diff_line>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload, let line else { return 0 }
    let collector = Unmanaged<DiffPrintCollector>.fromOpaque(payload).takeUnretainedValue()

    // libgit2 strips the +/-/space origin from content; prepend it so the
    // emitted text is a well-formed unified diff that parsers can classify.
    let origin = UInt8(bitPattern: line.pointee.origin)
    switch origin {
    case UInt8(ascii: "F"), UInt8(ascii: "H"), UInt8(ascii: "B"),
         UInt8(ascii: "="), UInt8(ascii: ">"), UInt8(ascii: "<"):
        // EOF origins are metadata. Their content already contains the
        // newline and "\\ No newline" annotation, not a file-line prefix.
        break
    default:
        collector.output.append(Character(Unicode.Scalar(origin)))
    }

    let length = Int(line.pointee.content_len)
    if let content = line.pointee.content, length > 0 {
        let data = Data(bytes: content, count: length)
        collector.output += String(decoding: data, as: UTF8.self)
    }

    return 0
}

private final class StashListCollector {
    var entries: [GitStashEntry] = []
}

nonisolated private func stashForeachCallback(
    index: Int,
    message: UnsafePointer<CChar>?,
    stashID: UnsafePointer<git_oid>?,
    payload: UnsafeMutableRawPointer?
) -> Int32 {
    guard let payload, let stashID else { return 0 }
    let collector = Unmanaged<StashListCollector>.fromOpaque(payload).takeUnretainedValue()

    let oidHex = oidToHex(stashID)
    let entryMessage = message.map { String(cString: $0) } ?? ""
    collector.entries.append(GitStashEntry(index: Int(index), oid: oidHex, message: entryMessage))
    return 0
}

// MARK: - Local Git Service

/// Performs git operations using the libgit2 C library directly.
///
/// This produces a real `.git` directory on the iOS filesystem,
/// compatible with other git clients — including the Obsidian Git plugin.
/// Replaces the GitHub REST API approach which only stored file contents.
final class LocalGitService: GitRepositoryProtocol, @unchecked Sendable {
    let localURL: URL
    private let pullOnlyBeforeCheckout: (@Sendable () -> Void)?
    private let pullOnlyAfterIndexLock: (@Sendable () -> Void)?
    private let pullOnlyBeforeIndexPublication: (@Sendable () throws -> Void)?
    private let pullOnlyBeforeFinalCheckout: (@Sendable () -> Void)?
    private let pullOnlyBeforeLFSReplacement: (@Sendable (String) -> Void)?
    private let stageAllBeforeWrite: (@Sendable () -> Void)?
    private let stageAllAfterIndexLock: (@Sendable () -> Void)?
    private let commitBeforeRefTransaction: (@Sendable () -> Void)?
    private let pushBeforeTransport: (@Sendable () -> Void)?
    private let pushAccepted: (@Sendable () -> Void)?

    /// One-time libgit2 global init.
    private static let initOnce: Void = { clibgit2_init() }()

    /// Read the configured origin without network access or parent-directory
    /// discovery. libgit2 resolves .git pointer files and shared worktree config.
    static func readOriginURL(at url: URL) -> String? {
        _ = initOnce
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        guard git_repository_open_ext(&repo, url.path, UInt32(GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue), nil) == 0 else { return nil }
        var remote: OpaquePointer?
        defer { if let remote { git_remote_free(remote) } }
        guard git_remote_lookup(&remote, repo, "origin") == 0,
              let value = git_remote_url(remote) else { return nil }
        return String(cString: value)
    }

    /// Set `core.precomposeunicode = true` on a repo so libgit2 transparently
    /// normalises filenames between NFC (git objects) and NFD (APFS/HFS+).
    /// Without this, Korean/Japanese/Chinese filenames appear as permanently
    /// modified and staging operations can silently mis-identify files.
    private static func setPrecomposeUnicode(repo: OpaquePointer?) {
        var config: OpaquePointer?
        defer { if let config { git_config_free(config) } }
        if git_repository_config(&config, repo) == 0, let config {
            git_config_set_bool(config, "core.precomposeunicode", 1)
        }
    }

    init(
        localURL: URL,
        pullOnlyBeforeCheckout: (@Sendable () -> Void)? = nil,
        pullOnlyAfterIndexLock: (@Sendable () -> Void)? = nil,
        pullOnlyBeforeIndexPublication: (@Sendable () throws -> Void)? = nil,
        pullOnlyBeforeFinalCheckout: (@Sendable () -> Void)? = nil,
        pullOnlyBeforeLFSReplacement: (@Sendable (String) -> Void)? = nil,
        stageAllBeforeWrite: (@Sendable () -> Void)? = nil,
        stageAllAfterIndexLock: (@Sendable () -> Void)? = nil,
        commitBeforeRefTransaction: (@Sendable () -> Void)? = nil,
        pushBeforeTransport: (@Sendable () -> Void)? = nil,
        pushAccepted: (@Sendable () -> Void)? = nil
    ) {
        _ = Self.initOnce
        self.localURL = localURL
        self.pullOnlyBeforeCheckout = pullOnlyBeforeCheckout
        self.pullOnlyAfterIndexLock = pullOnlyAfterIndexLock
        self.pullOnlyBeforeIndexPublication = pullOnlyBeforeIndexPublication
        self.pullOnlyBeforeFinalCheckout = pullOnlyBeforeFinalCheckout
        self.pullOnlyBeforeLFSReplacement = pullOnlyBeforeLFSReplacement
        self.stageAllBeforeWrite = stageAllBeforeWrite
        self.stageAllAfterIndexLock = stageAllAfterIndexLock
        self.commitBeforeRefTransaction = commitBeforeRefTransaction
        self.pushBeforeTransport = pushBeforeTransport
        self.pushAccepted = pushAccepted
    }

    /// Whether a `.git` directory exists at the local URL.
    var hasGitDirectory: Bool {
        FileManager.default.fileExists(
            atPath: localURL.appendingPathComponent(".git").path
        )
    }

    // MARK: - Clone / Remote Configuration

    static func validateFolderPublicationAuthor(name: String, email: String) throws {
        _ = try validatedGitSignatureIdentity(authorName: name, authorEmail: email)
    }

    /// Initial folder publication uses the same cross-process index safeguards
    /// as ordinary staging, while supplying its own reviewed entry set.
    static func folderPublicationIndexChecksum(_ index: OpaquePointer?) throws -> String {
        try indexChecksumHex(index)
    }

    static func writeFolderPublicationIndex(repo: OpaquePointer?, index: OpaquePointer?, baselineChecksum: String) throws {
        let lock = try lockUnchangedIndex(repo: repo, index: index, baselineChecksum: baselineChecksum)
        defer { lock.release() }
        try lock.prepare(index: index)
        try lock.commitPreparedIndex()
    }

    func setRemoteURL(name: String = "origin", url: String) async throws {
        let repoPath = self.localURL.path
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)

        try await Task.detached {
            guard !trimmedName.isEmpty, !trimmedURL.isEmpty else {
                throw LocalGitError.invalidRemoteURL
            }

            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var existingRemote: OpaquePointer?
            let lookupCode = git_remote_lookup(&existingRemote, repo, trimmedName)
            if let existingRemote { git_remote_free(existingRemote) }

            if lookupCode == GIT_ENOTFOUND.rawValue {
                var createdRemote: OpaquePointer?
                defer { if let createdRemote { git_remote_free(createdRemote) } }
                try git2Check(
                    git_remote_create(&createdRemote, repo, trimmedName, trimmedURL),
                    context: "Create remote \(trimmedName)"
                )
            } else {
                try git2Check(lookupCode, context: "Lookup remote \(trimmedName)")
                try git2Check(
                    git_remote_set_url(repo, trimmedName, trimmedURL),
                    context: "Set remote \(trimmedName) URL"
                )
            }
        }.value
    }

    func clone(remoteURL: String, pat: String, branch: String? = nil) async throws -> LocalCloneResult {
        #if DEBUG
        if let simulated = try await UITestSSHHostKeyFixture.cloneIfRequested(
            remoteURL: remoteURL, localURL: localURL, branch: branch
        ) {
            return simulated
        }
        #endif
        let trimmedBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedBranch = trimmedBranch?.isEmpty == false ? trimmedBranch : nil
        if let selectedBranch, let issue = GitBranchName.validationMessage(selectedBranch) {
            throw LocalGitError.cloneFailed(issue)
        }
        let dest = self.localURL.path
        let localURL = self.localURL
        let cancellationSignal = LocalGitCancellationSignal()
        let pat = Self.payload(pat, scopedIfNeededTo: remoteURL)

        let cloneOperation = Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }

            // Configure clone options with HTTPS/PAT and SSH-key callbacks.
            var opts = git_clone_options()
            git_clone_options_init(&opts, UInt32(GIT_CLONE_OPTIONS_VERSION))

            let ctx = CredentialContext(
                credentials: GitRemoteCredentials.fromTransportPayload(pat),
                remoteURL: remoteURL,
                cancellationSignal: cancellationSignal
            )
            ctx.progressPath = dest
            let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
            defer { Unmanaged<CredentialContext>.fromOpaque(ctxPtr).release() }

            opts.fetch_opts.callbacks.credentials = credentialCallback
            opts.fetch_opts.callbacks.certificate_check = certificateCheckCallback
            opts.fetch_opts.callbacks.transfer_progress = transferProgressCallback
            opts.fetch_opts.callbacks.payload = ctxPtr
            opts.fetch_opts.follow_redirects = ctx.redirectPolicy

            try cancellationSignal.checkCancellation()
            let code: Int32
            if let selectedBranch {
                // libgit2 borrows this C string for the synchronous clone.
                code = selectedBranch.withCString { branchName in
                    opts.checkout_branch = branchName
                    return git_clone(&repo, remoteURL, dest, &opts)
                }
            } else {
                code = git_clone(&repo, remoteURL, dest, &opts)
            }
            guard code == 0, let repo else {
                if cancellationSignal.isCancelled { throw CancellationError() }
                if let sshHostKeyTrustError = ctx.sshHostKeyTrustError {
                    throw LocalGitError.sshHostKeyTrustRequired(sshHostKeyTrustError)
                }
                if let refusal = ctx.refusal { throw refusal }
                throw LocalGitError.cloneFailed(
                    ctx.callbackErrorMessage ?? git2ErrorMessage(fallback: "git clone failed with error code \(code).")
                )
            }

            // Persist core.precomposeunicode so subsequent libgit2 calls on
            // this repo transparently handle NFC↔NFD for non-ASCII filenames.
            Self.setPrecomposeUnicode(repo: repo)

            // Read HEAD to get branch and commit SHA
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD after clone")

            let branch: String
            if let name = git_reference_shorthand(head) {
                branch = String(cString: name)
            } else {
                branch = "main"
            }

            let commitSHA = try oidToHex(directTarget(of: head, name: "HEAD"))
            let fileCount = Self.countFiles(in: localURL)

            return LocalCloneResult(commitSHA: commitSHA, branch: branch, fileCount: fileCount)
        }
        let result = try await withTaskCancellationHandler {
            try await cloneOperation.value
        } onCancel: {
            cancellationSignal.cancel()
            cloneOperation.cancel()
        }

        var lfsWarning: String?
        var lfsTrustError: GitLFSSSHHostKeyTrustError?
        do {
            let lfsResult = try await Self.hydrateLFSIfNeeded(localURL: localURL, pat: pat)
            if lfsResult.checkedOutCount > 0 {
                await DebugLogger.shared.info("lfs", "Hydrated Git LFS files after clone", detail: "\(lfsResult.checkedOutCount) files")
            }
        } catch LocalGitError.sshHostKeyTrustRequired(let trustError) {
            // The clone itself is complete; only Git LFS hydration is blocked
            // on trusting a host key (commonly a second key type presented by
            // the LFS connection's SSH stack). Surface the trust prompt with a
            // hydration-only retry instead of failing the whole clone.
            lfsTrustError = trustError
            await DebugLogger.shared.error(
                "lfs",
                "Git LFS hydration after clone blocked on SSH host key trust",
                detail: trustError.localizedDescription
            )
        } catch LocalGitError.lfsFailed(let message) {
            lfsWarning = "Clone completed, but some Git LFS files could not be downloaded: \(message)"
            await DebugLogger.shared.error("lfs", "Git LFS hydration after clone failed", detail: message)
        } catch LocalGitError.lfsEndpointApprovalRequired(let endpoint) {
            lfsWarning = LocalGitError.lfsEndpointApprovalRequired(endpoint).localizedDescription
            await DebugLogger.shared.warning("lfs", "Git LFS hydration after clone needs endpoint approval", detail: endpoint)
        } catch LocalGitError.lfsHydrationBlockedByLocalChanges(let path) {
            // Cloning itself is complete. A concurrent local edit must survive,
            // so report hydration as the warning rather than turning a finished
            // clone into a destructive retry opportunity.
            lfsWarning = LocalGitError.lfsHydrationBlockedByLocalChanges(path).localizedDescription
            await DebugLogger.shared.warning("lfs", "Git LFS hydration preserved a concurrent local edit", detail: path)
        }

        return LocalCloneResult(
            commitSHA: result.commitSHA,
            branch: result.branch,
            fileCount: Self.countFiles(in: localURL),
            lfsWarning: lfsWarning,
            lfsTrustError: lfsTrustError
        )
    }

    // MARK: - Pull (Fetch + Planning + Safe Fast-Forward)

    func pullPlan(pat: String) async throws -> PullPlan {
        let path = self.localURL.path
        let cancellationSignal = LocalGitCancellationSignal()

        return try await withTaskCancellationHandler {
            let plan = try await Task.detached {
                try cancellationSignal.checkCancellation()
                var repo: OpaquePointer?
                defer { if let repo { git_repository_free(repo) } }
                try git2Check(git_repository_open(&repo, path), context: "Open repo")
                // Clear locks an earlier, interrupted run of this app left
                // behind before anything reads or writes the repository.
                GitOwnLockJournal.recoverStaleLocks(gitDir: gitRepositoryDirectory(repo))

            try cancellationSignal.checkCancellation()
            // Mirror repoInfo(): persist core.precomposeunicode before any
            // status read so the dirty check agrees with the UI. Without
            // this, freshly-opened handles on repos cloned by older builds
            // can see NFC/NFD differences as uncommitted changes while the
            // health card (which sets the flag first) reports clean — and
            // the pull is blocked even though the workdir is logically clean.
            Self.setPrecomposeUnicode(repo: repo)
            let plannedRemoteIdentity = try Self.originIdentity(repo: repo)

            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            // A detached HEAD's shorthand is "HEAD", which would select the
            // symbolic refs/remotes/origin/HEAD below (issue #111).
            if git_repository_head_detached(repo) == 1 { throw LocalGitError.detachedHead }

            let localOidPtr = try directTarget(of: head, name: "HEAD")
            let localCommitSHA = oidToHex(localOidPtr)
            let branch: String
            if let name = git_reference_shorthand(head) {
                branch = String(cString: name)
            } else {
                branch = "main"
            }

            try cancellationSignal.checkCancellation()
            PullBreadcrumbs.stage("fetch", repositoryPath: path)
            defer { PullBreadcrumbs.end(repositoryPath: path) }
            try Self.fetchOrigin(repo: repo, pat: pat, cancellationSignal: cancellationSignal)
            try cancellationSignal.checkCancellation()

            let remoteRefName = "refs/remotes/origin/\(branch)"
            var remoteRef: OpaquePointer?
            defer { if let remoteRef { git_reference_free(remoteRef) } }
            let remoteLookupCode = git_reference_lookup(&remoteRef, repo, remoteRefName)
            if remoteLookupCode == GIT_ENOTFOUND.rawValue {
                return PullPlan(
                    action: .remoteBranchMissing,
                    branch: branch,
                    localCommitSHA: localCommitSHA,
                    remoteCommitSHA: "",
                    hasLocalChanges: try Self.hasUncommittedChanges(
                        repo: repo, cancellationSignal: cancellationSignal
                    ),
                    aheadBy: 0,
                    behindBy: 0,
                    remoteIdentity: plannedRemoteIdentity
                )
            }
            try git2Check(remoteLookupCode, context: "Lookup \(remoteRefName)")

            let remoteOidPtr = try directTarget(of: remoteRef, name: remoteRefName)
            let remoteCommitSHA = oidToHex(remoteOidPtr)

            // Fast path for unchanged repositories: when local and remote
            // point at the same commit, no pull is possible and the expensive
            // working-tree status scan is unnecessary — the dirty check only
            // classifies fast-forward vs blocked-by-local-changes, which both
            // require differing OIDs. `hasLocalChanges` is therefore only
            // meaningful when the OIDs differ; no consumer reads it for an
            // up-to-date plan.
            if git_oid_equal(localOidPtr, remoteOidPtr) != 0 {
                // Equal OIDs only prove the *refs* agree. An earlier update can
                // have moved the branch without finishing its checkout (issue
                // #130). The inspector checks just the paths of the last update,
                // not the whole vault, and is cached per HEAD.
                return PullPlan(
                    action: .upToDate,
                    branch: branch,
                    localCommitSHA: localCommitSHA,
                    remoteCommitSHA: remoteCommitSHA,
                    hasLocalChanges: false,
                    aheadBy: 0,
                    behindBy: 0,
                    remoteIdentity: plannedRemoteIdentity,
                    pendingCheckout: try? PendingCheckoutInspector.inspect(repo: repo)
                )
            }

            // Edits to files the incoming commits stop tracking don't block:
            // the fast-forward carries them over as ignored files (issue #137).
            PullBreadcrumbs.stage("scan", repositoryPath: path)
            let hasLocalChanges = try Self.hasBlockingLocalChanges(
                repo: repo, localOID: localOidPtr, remoteOID: remoteOidPtr,
                cancellationSignal: cancellationSignal
            )
            // Stale pre-update files also look like local changes; tell them apart
            // so the user is offered Finish Update instead of commit/discard.
            let pendingCheckout = hasLocalChanges ? (try? PendingCheckoutInspector.inspect(repo: repo)) : nil

            PullBreadcrumbs.stage("compare", repositoryPath: path)
            var ahead: Int = 0
            var behind: Int = 0
            try git2Check(
                git_graph_ahead_behind(&ahead, &behind, repo, localOidPtr, remoteOidPtr),
                context: "Compute ahead/behind"
            )

            let action = Self.classifyPullAction(
                ahead: ahead,
                behind: behind,
                hasLocalChanges: hasLocalChanges
            )

                return PullPlan(
                    action: action,
                    branch: branch,
                    localCommitSHA: localCommitSHA,
                    remoteCommitSHA: remoteCommitSHA,
                    hasLocalChanges: hasLocalChanges,
                    aheadBy: ahead,
                    behindBy: behind,
                    remoteIdentity: plannedRemoteIdentity,
                    pendingCheckout: pendingCheckout
                )
            }.value
            try cancellationSignal.checkCancellation()
            return plan
        } onCancel: {
            cancellationSignal.cancel()
        }
    }

    func pull(pat: String) async throws -> LocalPullResult {
        let plan = try await pullPlan(pat: pat)

        switch plan.action {
        case .upToDate:
            if let resumed = await resumePendingLFSHydrationForUpToDatePull(commitSHA: plan.localCommitSHA, pat: pat) {
                return resumed
            }
            return LocalPullResult(updated: false, newCommitSHA: plan.localCommitSHA)
        case .blockedByLocalChanges:
            throw LocalGitError.pullBlockedByLocalChanges
        case .diverged:
            throw LocalGitError.pullDiverged
        case .remoteBranchMissing:
            throw LocalGitError.pullRemoteBranchMissing(plan.branch)
        case .fastForward:
            return try await performSafeFastForward(branch: plan.branch, pat: pat, refetch: false, isPullOnly: false)
        }
    }

    func executePullOnly(pat: String, expectedBranch: String? = nil) async throws -> PullExecutionResult {
        try Task.checkCancellation()
        let plan = try await pullPlan(pat: pat)
        try Task.checkCancellation()
        if let expectedBranch, plan.branch != expectedBranch {
            throw LocalGitError.wrongBranch(expected: expectedBranch, actual: plan.branch)
        }
        switch plan.action {
        case .fastForward:
            do {
                try Task.checkCancellation()
                return PullExecutionResult(
                    plan: plan,
                    pullResult: try await performSafeFastForward(branch: plan.branch, pat: pat, refetch: false, isPullOnly: true)
                )
            } catch LocalGitError.pullBlockedByLocalChanges,
                    LocalGitError.lfsHydrationBlockedByLocalChanges(_) {
                // The working tree can change after fetch/planning but before
                // checkout. Preserve the typed, attention-worthy outcome.
                return PullExecutionResult(
                    plan: PullPlan(
                        action: .blockedByLocalChanges,
                        branch: plan.branch,
                        localCommitSHA: plan.localCommitSHA,
                        remoteCommitSHA: plan.remoteCommitSHA,
                        hasLocalChanges: true,
                        aheadBy: plan.aheadBy,
                        behindBy: plan.behindBy,
                        remoteIdentity: plan.remoteIdentity
                    ),
                    pullResult: nil
                )
            }
        case .upToDate:
            // Up to date can still owe LFS content from an interrupted run.
            let resumed = await resumePendingLFSHydrationForUpToDatePull(commitSHA: plan.localCommitSHA, pat: pat)
            return PullExecutionResult(plan: plan, pullResult: resumed)
        case .blockedByLocalChanges, .diverged, .remoteBranchMissing:
            return PullExecutionResult(plan: plan, pullResult: nil)
        }
    }

    func pullFastForward(branch: String, pat: String) async throws -> LocalPullResult {
        try await performSafeFastForward(branch: branch, pat: pat, refetch: false, isPullOnly: false)
    }

    func pullRebase(branch: String, pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult {
        try await performRebaseOntoOrigin(
            branch: branch,
            pat: pat,
            authorName: authorName,
            authorEmail: authorEmail,
            refetch: false
        )
    }

    /// Fast-forward that first sets aside local edits to files the incoming
    /// commits stop tracking (deleted there and ignored by the incoming root
    /// `.gitignore`), then puts them back as ignored, untracked files. On any
    /// failure the edits are restored as they were (issue #137).
    private func performSafeFastForward(branch: String, pat: String, refetch: Bool, isPullOnly: Bool) async throws -> LocalPullResult {
        let breadcrumbPath = localURL.path
        PullBreadcrumbs.stage("fast-forward", repositoryPath: breadcrumbPath)
        defer { PullBreadcrumbs.end(repositoryPath: breadcrumbPath) }
        let carried = try await setAsideIncomingUntrackedChanges(branch: branch)
        do {
            let result = try await performSafeFastForwardCore(branch: branch, pat: pat, refetch: refetch, isPullOnly: isPullOnly)
            Self.restoreIncomingUntrackedChanges(carried, root: localURL)
            return result
        } catch {
            Self.restoreIncomingUntrackedChanges(carried, root: localURL)
            throw error
        }
    }

    private func performSafeFastForwardCore(branch: String, pat: String, refetch: Bool, isPullOnly: Bool) async throws -> LocalPullResult {
        let path = self.localURL.path
        let localURL = self.localURL
        let pullOnlyBeforeCheckout = self.pullOnlyBeforeCheckout
        let pullOnlyAfterIndexLock = self.pullOnlyAfterIndexLock
        let pullOnlyBeforeLFSReplacement = self.pullOnlyBeforeLFSReplacement
        let cancellationSignal = LocalGitCancellationSignal()

        let fastForward = try await withTaskCancellationHandler {
            try await Task.detached {
                try cancellationSignal.checkCancellation()
                var repo: OpaquePointer?
                defer { if let repo { git_repository_free(repo) } }
                try git2Check(git_repository_open(&repo, path), context: "Open repo")

            try cancellationSignal.checkCancellation()
            Self.setPrecomposeUnicode(repo: repo)

            if try Self.hasUncommittedChanges(repo: repo, cancellationSignal: cancellationSignal) {
                throw LocalGitError.pullBlockedByLocalChanges
            }

            if refetch {
                try cancellationSignal.checkCancellation()
                try Self.fetchOrigin(repo: repo, pat: pat, cancellationSignal: cancellationSignal)
                try cancellationSignal.checkCancellation()
            }

            let remoteRefName = "refs/remotes/origin/\(branch)"
            var remoteRef: OpaquePointer?
            defer { if let remoteRef { git_reference_free(remoteRef) } }
            let remoteLookupCode = git_reference_lookup(&remoteRef, repo, remoteRefName)
            if remoteLookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.pullRemoteBranchMissing(branch)
            }
            try git2Check(remoteLookupCode, context: "Lookup \(remoteRefName)")

            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            if git_repository_head_detached(repo) == 1 { throw LocalGitError.detachedHead }

            // HEAD can be changed by another process after fetch/planning.
            // Re-read and verify it immediately before any checkout so the
            // pull-only path never switches or updates a different branch.
            let actualBranch = git_reference_shorthand(head).map { String(cString: $0) } ?? "HEAD"
            guard actualBranch == branch else {
                throw LocalGitError.wrongBranch(expected: branch, actual: actualBranch)
            }

            let localOidPtr = try directTarget(of: head, name: "HEAD")
            let remoteOidPtr = try directTarget(of: remoteRef, name: remoteRefName)
            var expectedLocalOid = localOidPtr.pointee

            if git_oid_equal(localOidPtr, remoteOidPtr) != 0 {
                return (result: LocalPullResult(updated: false, newCommitSHA: oidToHex(localOidPtr)), changedPaths: [String]())
            }

            // The repository may be modified by another process between the
            // earlier plan and this mutation phase. Classify these freshly-read
            // OIDs and refuse anything except a true clean fast-forward.
            var ahead = 0
            var behind = 0
            try git2Check(
                git_graph_ahead_behind(&ahead, &behind, repo, localOidPtr, remoteOidPtr),
                context: "Revalidate fast-forward relation"
            )
            guard ahead == 0, behind > 0 else {
                throw LocalGitError.pullDiverged
            }

            let changedPaths = try Self.changedPathsBetween(repo: repo, oldOID: localOidPtr, newOID: remoteOidPtr)

            var localCommit: OpaquePointer?
            defer { if let localCommit { git_commit_free(localCommit) } }
            try git2Check(
                git_commit_lookup(&localCommit, repo, &expectedLocalOid),
                context: "Lookup local commit for checkout baseline"
            )
            var localTree: OpaquePointer?
            defer { if let localTree { git_tree_free(localTree) } }
            try git2Check(git_commit_tree(&localTree, localCommit), context: "Get local checkout baseline tree")

            var remoteOidCopy = remoteOidPtr.pointee
            var remoteCommit: OpaquePointer?
            defer { if let remoteCommit { git_commit_free(remoteCommit) } }
            try git2Check(
                git_commit_lookup(&remoteCommit, repo, &remoteOidCopy),
                context: "Lookup remote commit"
            )

            var remoteTree: OpaquePointer?
            defer { if let remoteTree { git_tree_free(remoteTree) } }
            try git2Check(git_commit_tree(&remoteTree, remoteCommit), context: "Get remote tree")

            var checkoutOpts = git_checkout_options()
            git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
            checkoutOpts.baseline = localTree

            // Re-read immediately before checkout. Another process or Files
            // provider may have changed the worktree since planning or the
            // earlier guard; automation must fail closed rather than overwrite.
            if try Self.hasUncommittedChanges(repo: repo, cancellationSignal: cancellationSignal) {
                throw LocalGitError.pullBlockedByLocalChanges
            }
            if isPullOnly { pullOnlyBeforeCheckout?() }
            try cancellationSignal.checkCancellation()

            // Hold both HEAD and the checked-out branch ref from the final OID
            // validation through checkout/index mutation and the ref commit.
            // This prevents another Git process from advancing the branch after
            // ancestry validation and having automation overwrite its commit.
            let localRefName = "refs/heads/\(branch)"
            // Declared before the transaction and index lock so it ends only
            // after both released their lock files (defers run in reverse).
            // `recover: false`: the repository was opened and read already
            // (`pullPlan` and the repository lease recovered before that).
            // A lock still in the way is recovered by the busy-lock retry.
            let lockJournal = GitOwnLockJournal.Section(gitDir: gitRepositoryDirectory(repo), recover: false)
            defer { lockJournal.end() }
            // Declared before the index lock so the ref locks are released
            // only after the index lock (defers run in reverse): an index
            // swapped back on failure is never visible with the refs unlocked.
            var refTransaction: OpaquePointer?
            defer { if let refTransaction { git_transaction_free(refTransaction) } }
            try cancellationSignal.checkCancellation()
            // One wait budget for the index, HEAD and the branch together, so
            // a blocked pull gives up after at most that long.
            let lockDeadline = ProcessInfo.processInfo.systemUptime + gitRefLockWaitTimeout

            // Hold Git's conventional shared-index lock across the final
            // conflict/worktree checks, SAFE checkout, index serialization,
            // and ref transaction. libgit2 performs checkout against a private
            // disk-backed copy, so its own index writer never removes or
            // replaces the shared lock owned by this critical section.
            var guardedIndex: OpaquePointer?
            defer { if let guardedIndex { git_index_free(guardedIndex) } }
            try git2Check(git_repository_index(&guardedIndex, repo), context: "Open guarded fast-forward index")
            let indexLock: GitIndexFileLock
            do {
                indexLock = try await GitIndexFileLock.acquire(
                    index: guardedIndex,
                    waitTimeout: max(0, lockDeadline - ProcessInfo.processInfo.systemUptime),
                    cancellationSignal: cancellationSignal,
                    journal: lockJournal
                )
            } catch LocalGitError.indexLocked {
                let indexPath = git_index_path(guardedIndex).map { String(cString: $0) } ?? gitRepositoryDirectory(repo) + "index"
                throw gitHeldLockError(
                    path: indexPath + ".lock",
                    // Shown only when the lock was released after the wait
                    // gave up, so don't claim it is still held.
                    reason: String(localized: "The lock was released while waiting. Try again.")
                )
            }
            defer { indexLock.release() }
            // Take the ref locks after index.lock, in Git's own order
            // (`git commit` holds index.lock while it locks HEAD). Waiting for
            // index.lock with HEAD.lock already held could make another
            // client's commit fail on HEAD.lock during that wait.
            try await lockRefsInNewTransaction(
                &refTransaction, repo: repo, refNames: ["HEAD", localRefName],
                context: "Create fast-forward ref transaction", journal: lockJournal,
                deadline: lockDeadline, cancellationSignal: cancellationSignal
            )
            try git2Check(git_index_read(guardedIndex, 1), context: "Refresh guarded fast-forward index")
            try Self.ensureNoActiveConflict(repo: repo, index: guardedIndex)
            if isPullOnly { pullOnlyAfterIndexLock?() }

            guard let rawIndexPath = git_index_path(guardedIndex) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
            }
            let privateIndexPath = String(cString: rawIndexPath) + ".gitsync-checkout-" + UUID().uuidString
            defer {
                privateIndexPath.withCString { _ = Darwin.unlink($0) }
                (privateIndexPath + ".lock").withCString { _ = Darwin.unlink($0) }
            }
            var checkoutIndex: OpaquePointer?
            defer { if let checkoutIndex { git_index_free(checkoutIndex) } }
            try privateIndexPath.withCString { path in
                try git2Check(git_index_open(&checkoutIndex, path), context: "Create private fast-forward index")
            }
            try git2Check(
                git_index_set_version(checkoutIndex, git_index_version(guardedIndex)),
                context: "Preserve private index version"
            )
            let guardedCapabilities = git_index_caps(guardedIndex)
            if guardedCapabilities >= 0 {
                try git2Check(
                    git_index_set_caps(checkoutIndex, guardedCapabilities),
                    context: "Preserve private index capabilities"
                )
            }
            for position in 0..<git_index_entrycount(guardedIndex) {
                guard let entry = git_index_get_byindex(guardedIndex, position) else { continue }
                try git2Check(git_index_add(checkoutIndex, entry), context: "Copy private index entry")
            }
            try git2Check(git_index_write(checkoutIndex), context: "Write private fast-forward index")
            try git2Check(clibgit2_repository_set_index(repo, checkoutIndex), context: "Use private fast-forward index")
            defer { _ = clibgit2_repository_set_index(repo, guardedIndex) }

            var lockedHead: OpaquePointer?
            defer { if let lockedHead { git_reference_free(lockedHead) } }
            try git2Check(git_repository_head(&lockedHead, repo), context: "Re-read locked HEAD")
            let lockedBranch = git_reference_shorthand(lockedHead).map { String(cString: $0) } ?? "HEAD"
            guard lockedBranch == branch else {
                throw LocalGitError.wrongBranch(expected: branch, actual: lockedBranch)
            }
            guard let lockedLocalOid = git_reference_target(lockedHead),
                  git_oid_equal(lockedLocalOid, &expectedLocalOid) != 0 else {
                throw LocalGitError.pullDiverged
            }
            // Files that had to be read get their size and dates recorded in
            // the private index (the repository's index at this point).
            if try Self.hasUncommittedChanges(
                repo: repo, cancellationSignal: cancellationSignal, refreshingIndex: true
            ) {
                throw LocalGitError.pullBlockedByLocalChanges
            }

            // Build the exact remote-tree index before mutating the worktree.
            // This lets index publication fail with HEAD and worktree untouched.
            let publicationIndexPath = String(cString: rawIndexPath) + ".gitsync-publication-" + UUID().uuidString
            defer {
                publicationIndexPath.withCString { _ = Darwin.unlink($0) }
                (publicationIndexPath + ".lock").withCString { _ = Darwin.unlink($0) }
            }
            var publicationIndex: OpaquePointer?
            defer { if let publicationIndex { git_index_free(publicationIndex) } }
            try publicationIndexPath.withCString { path in
                try git2Check(git_index_open(&publicationIndex, path), context: "Create fast-forward publication index")
            }
            try git2Check(
                git_index_set_version(publicationIndex, git_index_version(guardedIndex)),
                context: "Preserve publication index version"
            )
            if guardedCapabilities >= 0 {
                try git2Check(
                    git_index_set_caps(publicationIndex, guardedCapabilities),
                    context: "Preserve publication index capabilities"
                )
            }
            // `git_index_read_tree` keeps the recorded size and dates of files
            // that stay the same, but only from entries already in this index.
            // Without them every later scan reads each file in full (#520).
            for position in 0..<git_index_entrycount(checkoutIndex) {
                guard let entry = git_index_get_byindex(checkoutIndex, position) else { continue }
                try git2Check(git_index_add(publicationIndex, entry), context: "Seed publication index entry")
            }
            try git2Check(git_index_read_tree(publicationIndex, remoteTree), context: "Build remote-tree publication index")
            try GitLFSService.recordPointerSizes(repo: repo, index: publicationIndex)
            // After the publication index was seeded: these details are only
            // for the checkout below and must not reach the shared index.
            try Self.matchUntouchedFilesForCheckout(
                index: checkoutIndex, root: localURL, changedPaths: Set(changedPaths)
            )
            try indexLock.prepare(index: publicationIndex)
            try git2Check(
                git_transaction_set_target(refTransaction, localRefName, &remoteOidCopy, nil, "pull: fast-forward"),
                context: "Queue branch ref update"
            )

            // Cancellation is interruptible through this point. Once LFS
            // normalization begins, index swap + branch commit + SAFE checkout
            // form one short noninterruptible coherence window. The index swap
            // retains the old index at `.git/index.lock` until checkout ends.
            try cancellationSignal.checkCancellation()
            PullBreadcrumbs.stage("checkout", repositoryPath: path)
            var lfsNormalizations: [GitLFSCheckoutNormalization] = []
            do {
                lfsNormalizations = try GitLFSService.normalizeHydratedFilesForSafeCheckout(
                    repo: repo,
                    repositoryURL: localURL,
                    paths: changedPaths
                )
                if isPullOnly { try self.pullOnlyBeforeIndexPublication?() }
                // Record the update before the branch moves. If checkout does not
                // finish (conflict, crash, file provider error), the next pull
                // still knows which files are behind HEAD (issue #130).
                PendingCheckoutInspector.writeMarker(
                    repo: repo,
                    oldOID: oidToHex(&expectedLocalOid),
                    newOID: oidToHex(&remoteOidCopy)
                )
                try indexLock.publishPreparedIndexRetainingLock(
                    refName: localRefName,
                    oldOID: oidToHex(&expectedLocalOid),
                    newOID: oidToHex(&remoteOidCopy)
                )
                try git2Check(git_transaction_commit(refTransaction), context: "Commit branch ref update")

                // The ref and shared index now authoritatively name the remote
                // commit. SAFE checkout may still discover a last-moment editor
                // write; preserve it and return an explicit updated-with-attention
                // outcome instead of force-overwriting or reporting no update.
                if isPullOnly { self.pullOnlyBeforeFinalCheckout?() }
                var checkoutCode = git_checkout_tree(repo, remoteTree, &checkoutOpts)
                var retriedReport: PendingCheckoutReport?
                if checkoutCode == GIT_ECONFLICT.rawValue {
                    // SAFE checkout writes nothing when any file conflicts, so a
                    // single rewritten file (e.g. .obsidian/workspace-mobile.json)
                    // would hold back every other note. Write the files that are
                    // safe to write and keep the conflicting ones as local edits.
                    checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
                        | GIT_CHECKOUT_ALLOW_CONFLICTS.rawValue
                    checkoutCode = git_checkout_tree(repo, remoteTree, &checkoutOpts)
                    if checkoutCode == 0 {
                        var baseOID = expectedLocalOid
                        var targetOID = remoteOidCopy
                        retriedReport = try? PendingCheckoutInspector.classify(
                            repo: repo, baseOID: &baseOID, headOID: &targetOID, index: nil
                        )
                    }
                }
                let indexLockReleased = indexLock.finalizePublishedIndex()
                if checkoutCode != 0 {
                    GitLFSService.rollbackHydratedFilesAfterFailedCheckout(lfsNormalizations)
                    let detail = checkoutCode == GIT_ECONFLICT.rawValue
                        ? LocalGitError.pullBlockedByLocalChanges.localizedDescription
                        : git2ErrorMessage(fallback: String(localized: "The working tree checkout did not complete."))
                    return (
                        result: LocalPullResult(
                            updated: true,
                            newCommitSHA: oidToHex(&remoteOidCopy),
                            attention: .checkoutIncomplete(message: detail)
                        ),
                        changedPaths: changedPaths
                    )
                }
                if !indexLockReleased {
                    return (
                        result: LocalPullResult(
                            updated: true,
                            newCommitSHA: oidToHex(&remoteOidCopy),
                            attention: .checkoutIncomplete(
                                message: String(localized: "Could not publish the updated Git index.")
                            )
                        ),
                        changedPaths: changedPaths
                    )
                }
                if let retriedReport, retriedReport.needsFinishing {
                    return (
                        result: LocalPullResult(
                            updated: true,
                            newCommitSHA: oidToHex(&remoteOidCopy),
                            attention: .workingTreeNotUpdated(retriedReport)
                        ),
                        changedPaths: changedPaths
                    )
                }
                PendingCheckoutInspector.clearMarker(repo: repo)
                PendingCheckoutInspector.markVerified(repo: repo, headOID: oidToHex(&remoteOidCopy))
                if let kept = retriedReport?.localEditPaths, !kept.isEmpty {
                    return (
                        result: LocalPullResult(
                            updated: true,
                            newCommitSHA: oidToHex(&remoteOidCopy),
                            attention: .localEditsKept(paths: kept)
                        ),
                        changedPaths: changedPaths
                    )
                }
            } catch {
                PendingCheckoutInspector.clearMarker(repo: repo)
                // No operation after a successful ref commit throws. Therefore
                // this path still has the old ref; lock release swaps the old
                // index back, and LFS rollback is compare-and-atomic.
                GitLFSService.rollbackHydratedFilesAfterFailedCheckout(lfsNormalizations)
                throw error
            }

                return (result: LocalPullResult(updated: true, newCommitSHA: oidToHex(&remoteOidCopy)), changedPaths: changedPaths)
            }.value
        } onCancel: {
            cancellationSignal.cancel()
        }

        // The ref transaction has committed before this point. Preserve an
        // explicit checkout attention outcome and do not attempt LFS hydration
        // against a worktree whose SAFE checkout did not fully complete.
        switch fastForward.result.attention {
        case nil, .localEditsKept:
            // The working tree is coherent apart from kept local edits; LFS
            // hydration still has to run for the files that were written.
            break
        default:
            return fastForward.result
        }

        // Every later cancellation or hydration failure must return the new SHA
        // with attention instead of implying HEAD did not move.
        if fastForward.result.updated {
            // HEAD has moved: from here on, the changed files' LFS content is
            // owed even if this run stops before downloading it (issue #353).
            _ = GitLFSPendingHydration.merge(fastForward.changedPaths, into: localURL)
        }
        if cancellationSignal.isCancelled || Task.isCancelled {
            return LocalPullResult(
                updated: fastForward.result.updated,
                newCommitSHA: fastForward.result.newCommitSHA,
                attention: fastForward.result.updated ? .cancelledAfterUpdate : nil
            )
        }
        if fastForward.result.updated {
            do {
                let lfsResult = try await Self.hydrateLFSIfNeeded(
                    localURL: localURL,
                    pat: pat,
                    candidatePaths: fastForward.changedPaths,
                    beforeReplacement: pullOnlyBeforeLFSReplacement
                )
                if lfsResult.checkedOutCount > 0 {
                    await DebugLogger.shared.info("lfs", "Hydrated Git LFS files after pull", detail: "\(lfsResult.checkedOutCount) files")
                }
            } catch is CancellationError {
                return LocalPullResult(updated: true, newCommitSHA: fastForward.result.newCommitSHA,
                                       attention: .cancelledAfterUpdate)
            } catch LocalGitError.lfsHydrationBlockedByLocalChanges(let path) {
                return LocalPullResult(updated: true, newCommitSHA: fastForward.result.newCommitSHA,
                                       attention: .lfsHydrationBlockedByLocalChanges(path: path))
            } catch LocalGitError.sshHostKeyTrustRequired(let error) {
                return LocalPullResult(updated: true, newCommitSHA: fastForward.result.newCommitSHA,
                                       attention: .lfsAuthenticationOrTrustRequired(message: error.localizedDescription))
            } catch let error as LocalGitError {
                return LocalPullResult(updated: true, newCommitSHA: fastForward.result.newCommitSHA,
                                       attention: .lfsHydrationFailed(message: error.localizedDescription))
            } catch {
                return LocalPullResult(updated: true, newCommitSHA: fastForward.result.newCommitSHA,
                                       attention: .lfsHydrationFailed(message: error.localizedDescription))
            }
        }
        return fastForward.result
    }

    private func performRebaseOntoOrigin(
        branch: String,
        pat: String,
        authorName: String,
        authorEmail: String,
        refetch: Bool
    ) async throws -> LocalPullResult {
        let path = self.localURL.path
        let localURL = self.localURL

        let rebaseResult = try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")

            Self.setPrecomposeUnicode(repo: repo)

            if try Self.hasUncommittedChanges(repo: repo) {
                throw LocalGitError.pullBlockedByLocalChanges
            }

            if refetch {
                try Self.fetchOrigin(repo: repo, pat: pat)
            }

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")

            guard let oldHeadOid = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for rebase"))
            }
            var oldHeadOidCopy = oldHeadOid.pointee

            let remoteRefName = "refs/remotes/origin/\(branch)"
            var remoteRef: OpaquePointer?
            defer { if let remoteRef { git_reference_free(remoteRef) } }
            let remoteLookupCode = git_reference_lookup(&remoteRef, repo, remoteRefName)
            if remoteLookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.pullRemoteBranchMissing(branch)
            }
            try git2Check(remoteLookupCode, context: "Lookup \(remoteRefName)")

            guard let remoteOid = git_reference_target(remoteRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve remote branch target for rebase"))
            }

            if git_oid_equal(&oldHeadOidCopy, remoteOid) != 0 {
                return (result: LocalPullResult(updated: false, newCommitSHA: oidToHex(&oldHeadOidCopy)), changedPaths: [String]())
            }

            var ahead: Int = 0
            var behind: Int = 0
            try git2Check(
                git_graph_ahead_behind(&ahead, &behind, repo, &oldHeadOidCopy, remoteOid),
                context: "Compute ahead/behind for rebase"
            )

            if ahead == 0 && behind > 0 {
                // This explicit rebase action should still use the safer and
                // simpler fast-forward path when no local commits need replaying.
                throw LocalGitError.libgit2(String(localized: "Internal error: rebase requested for a fast-forward pull"))
            }
            if behind == 0 {
                return (result: LocalPullResult(updated: false, newCommitSHA: oidToHex(&oldHeadOidCopy)), changedPaths: [String]())
            }

            var annotatedRemote: OpaquePointer?
            defer { if let annotatedRemote { git_annotated_commit_free(annotatedRemote) } }
            try git2Check(
                git_annotated_commit_from_ref(&annotatedRemote, repo, remoteRef),
                context: "Create annotated remote commit for rebase"
            )

            var rebaseOpts = git_rebase_options()
            git_rebase_options_init(&rebaseOpts, UInt32(GIT_REBASE_OPTIONS_VERSION))
            rebaseOpts.merge_options.flags = UInt32(GIT_MERGE_FIND_RENAMES.rawValue)
            rebaseOpts.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue

            var rebase: OpaquePointer?
            defer { if let rebase { git_rebase_free(rebase) } }
            try git2Check(
                git_rebase_init(&rebase, repo, nil, annotatedRemote, annotatedRemote, &rebaseOpts),
                context: "Start rebase"
            )

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            try Self.advanceRebase(repo: repo, rebase: rebase, signature: signature)

            var newHeadRef: OpaquePointer?
            defer { if let newHeadRef { git_reference_free(newHeadRef) } }
            try git2Check(git_repository_head(&newHeadRef, repo), context: "Read rebased HEAD")
            guard let newHeadOid = git_reference_target(newHeadRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve rebased HEAD"))
            }

            let changedPaths = try Self.changedPathsBetween(repo: repo, oldOID: &oldHeadOidCopy, newOID: newHeadOid)
            return (result: LocalPullResult(updated: true, newCommitSHA: oidToHex(newHeadOid)), changedPaths: changedPaths)
        }.value

        if rebaseResult.result.updated {
            let lfsResult = try await Self.hydrateLFSIfNeeded(
                localURL: localURL,
                pat: pat,
                candidatePaths: rebaseResult.changedPaths
            )
            if lfsResult.checkedOutCount > 0 {
                await DebugLogger.shared.info("lfs", "Hydrated Git LFS files after rebase", detail: "\(lfsResult.checkedOutCount) files")
            }
        }

        return rebaseResult.result
    }

    // MARK: - Branches

    func listBranches() async throws -> BranchInventory {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            let isDetached = git_repository_head_detached(repo) == 1
            var detachedHeadOID: String? = nil
            var currentBranchShortName: String? = nil

            if isDetached {
                var headRef: OpaquePointer?
                defer { if let headRef { git_reference_free(headRef) } }
                if git_repository_head(&headRef, repo) == 0,
                   let oid = git_reference_target(headRef) {
                    detachedHeadOID = oidToHex(oid)
                }
            } else {
                var headRef: OpaquePointer?
                defer { if let headRef { git_reference_free(headRef) } }
                if git_repository_head(&headRef, repo) == 0,
                   let shorthand = git_reference_shorthand(headRef) {
                    currentBranchShortName = String(cString: shorthand)
                }
            }

            var iterator: OpaquePointer?
            defer { if let iterator { git_branch_iterator_free(iterator) } }
            try git2Check(
                git_branch_iterator_new(&iterator, repo, GIT_BRANCH_ALL),
                context: "Create branch iterator"
            )

            var localBranches: [GitBranchInfo] = []
            var remoteBranches: [GitBranchInfo] = []

            while true {
                var ref: OpaquePointer?
                var branchType = GIT_BRANCH_LOCAL
                let nextCode = git_branch_next(&ref, &branchType, iterator)

                if nextCode == GIT_ITEROVER.rawValue {
                    break
                }

                try git2Check(nextCode, context: "Iterate branches")
                guard let ref else { continue }
                defer { git_reference_free(ref) }

                guard let namePtr = git_reference_name(ref),
                      let shortNamePtr = git_reference_shorthand(ref) else {
                    continue
                }

                let fullName = String(cString: namePtr)
                let shortName = String(cString: shortNamePtr)

                if branchType == GIT_BRANCH_REMOTE && shortName.hasSuffix("/HEAD") {
                    continue
                }

                let scope: GitBranchScope = (branchType == GIT_BRANCH_REMOTE) ? .remote : .local
                let isCurrent = scope == .local && shortName == currentBranchShortName

                var upstreamShortName: String? = nil
                var aheadBy: Int? = nil
                var behindBy: Int? = nil

                if scope == .local {
                    var upstreamRef: OpaquePointer?
                    defer { if let upstreamRef { git_reference_free(upstreamRef) } }

                    let upstreamCode = git_branch_upstream(&upstreamRef, ref)
                    if upstreamCode == 0, let upstreamRef {
                        if let upstreamShorthand = git_reference_shorthand(upstreamRef) {
                            upstreamShortName = String(cString: upstreamShorthand)
                        }

                        if let localOID = git_reference_target(ref),
                           let upstreamOID = git_reference_target(upstreamRef) {
                            var ahead = 0
                            var behind = 0
                            if git_graph_ahead_behind(&ahead, &behind, repo, localOID, upstreamOID) == 0 {
                                aheadBy = ahead
                                behindBy = behind
                            }
                        }
                    } else if upstreamCode != GIT_ENOTFOUND.rawValue {
                        try git2Check(upstreamCode, context: "Read branch upstream")
                    }
                }

                let info = GitBranchInfo(
                    name: fullName,
                    shortName: shortName,
                    scope: scope,
                    isCurrent: isCurrent,
                    upstreamShortName: upstreamShortName,
                    aheadBy: aheadBy,
                    behindBy: behindBy
                )

                if scope == .local {
                    localBranches.append(info)
                } else {
                    remoteBranches.append(info)
                }
            }

            localBranches.sort { $0.shortName.localizedCaseInsensitiveCompare($1.shortName) == .orderedAscending }
            remoteBranches.sort { $0.shortName.localizedCaseInsensitiveCompare($1.shortName) == .orderedAscending }

            return BranchInventory(local: localBranches, remote: remoteBranches, detachedHeadOID: detachedHeadOID)
        }.value
    }

    func createBranch(name: String) async throws {
        let repoPath = self.localURL.path
        let branchName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !branchName.isEmpty else {
            throw LocalGitError.branchNotFound(name)
        }

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var existing: OpaquePointer?
            defer { if let existing { git_reference_free(existing) } }
            let lookupCode = git_branch_lookup(&existing, repo, branchName, GIT_BRANCH_LOCAL)
            if lookupCode == 0 {
                throw LocalGitError.branchAlreadyExists(branchName)
            }
            if lookupCode != GIT_ENOTFOUND.rawValue {
                try git2Check(lookupCode, context: "Lookup branch \(branchName)")
            }

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")
            guard let headOid = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD target while creating branch"))
            }

            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headOidCopy = headOid.pointee
            try git2Check(
                git_commit_lookup(&headCommit, repo, &headOidCopy),
                context: "Lookup HEAD commit"
            )

            var newBranchRef: OpaquePointer?
            defer { if let newBranchRef { git_reference_free(newBranchRef) } }
            try branchName.withCString { cName in
                try git2Check(
                    git_branch_create(&newBranchRef, repo, cName, headCommit, 0),
                    context: "Create branch \(branchName)"
                )
            }
        }.value
    }

    func switchBranch(name: String) async throws {
        let repoPath = self.localURL.path
        let branchName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            if try Self.hasUncommittedChanges(repo: repo) {
                throw LocalGitError.checkoutBlockedByLocalChanges
            }

            var branchRef: OpaquePointer?
            defer { if let branchRef { git_reference_free(branchRef) } }
            let lookupCode = git_branch_lookup(&branchRef, repo, branchName, GIT_BRANCH_LOCAL)
            if lookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.branchNotFound(branchName)
            }
            try git2Check(lookupCode, context: "Lookup branch \(branchName)")

            var targetObject: OpaquePointer?
            defer { if let targetObject { git_object_free(targetObject) } }
            try git2Check(
                git_reference_peel(&targetObject, branchRef, GIT_OBJECT_COMMIT),
                context: "Resolve branch target \(branchName)"
            )

            var checkoutOpts = git_checkout_options()
            git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue

            try git2Check(
                git_checkout_tree(repo, targetObject, &checkoutOpts),
                context: "Checkout branch tree \(branchName)"
            )

            guard let fullRefName = git_reference_name(branchRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not read branch ref name for \(branchName)"))
            }
            try git2Check(git_repository_set_head(repo, fullRefName), context: "Set HEAD to \(branchName)")
        }.value
    }

    /// Checks out a remote-tracking branch (e.g. `origin/feature-x`) the way
    /// `git switch feature-x` does: reuses a local `feature-x` when one exists,
    /// otherwise creates it at the remote commit with `origin/feature-x` as
    /// its upstream. Returns the local branch name that is now checked out.
    @discardableResult
    func checkoutRemoteBranch(remoteName: String) async throws -> String {
        let repoPath = self.localURL.path
        let remoteShortName = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var remoteRef: OpaquePointer?
            defer { if let remoteRef { git_reference_free(remoteRef) } }
            let remoteLookup = git_branch_lookup(&remoteRef, repo, remoteShortName, GIT_BRANCH_REMOTE)
            if remoteLookup == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.branchNotFound(remoteShortName)
            }
            try git2Check(remoteLookup, context: "Lookup remote branch \(remoteShortName)")

            // Strip the remote's own name ("origin/") rather than guessing at
            // the first slash, so branch names with slashes keep them.
            guard let remoteRefName = git_reference_name(remoteRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not read branch ref name for \(remoteShortName)"))
            }
            var remoteNameBuf = git_buf()
            defer { git_buf_dispose(&remoteNameBuf) }
            try git2Check(
                git_branch_remote_name(&remoteNameBuf, repo, remoteRefName),
                context: "Read remote of \(remoteShortName)"
            )
            let remote = String(cString: remoteNameBuf.ptr)
            guard remoteShortName.hasPrefix(remote + "/") else {
                throw LocalGitError.branchNotFound(remoteShortName)
            }
            let localName = String(remoteShortName.dropFirst(remote.count + 1))
            guard !localName.isEmpty, localName != "HEAD" else {
                throw LocalGitError.branchNotFound(remoteShortName)
            }

            if try Self.hasUncommittedChanges(repo: repo) {
                throw LocalGitError.checkoutBlockedByLocalChanges
            }

            var localRef: OpaquePointer?
            defer { if let localRef { git_reference_free(localRef) } }
            let localLookup = git_branch_lookup(&localRef, repo, localName, GIT_BRANCH_LOCAL)
            let localExists: Bool
            if localLookup == 0 {
                localExists = true
            } else if localLookup == GIT_ENOTFOUND.rawValue {
                localExists = false
            } else {
                try git2Check(localLookup, context: "Lookup branch \(localName)")
                localExists = false
            }

            // A local branch with that name already exists: switch to it
            // instead of creating a duplicate or moving it.
            let sourceRef = localExists ? localRef : remoteRef
            var targetObject: OpaquePointer?
            defer { if let targetObject { git_object_free(targetObject) } }
            try git2Check(
                git_reference_peel(&targetObject, sourceRef, GIT_OBJECT_COMMIT),
                context: "Resolve branch target \(remoteShortName)"
            )

            // Update the working tree first so a failed checkout leaves no new
            // branch behind.
            var checkoutOpts = git_checkout_options()
            git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
            try git2Check(
                git_checkout_tree(repo, targetObject, &checkoutOpts),
                context: "Checkout branch tree \(localName)"
            )

            if !localExists {
                var createdRef: OpaquePointer?
                try localName.withCString { cName in
                    try git2Check(
                        git_branch_create(&createdRef, repo, cName, targetObject, 0),
                        context: "Create branch \(localName)"
                    )
                }
                localRef = createdRef
                try remoteShortName.withCString { cUpstream in
                    try git2Check(
                        git_branch_set_upstream(localRef, cUpstream),
                        context: "Set upstream of \(localName) to \(remoteShortName)"
                    )
                }
            }

            guard let fullRefName = git_reference_name(localRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not read branch ref name for \(localName)"))
            }
            try git2Check(git_repository_set_head(repo, fullRefName), context: "Set HEAD to \(localName)")
            return localName
        }.value
    }

    func deleteBranch(name: String) async throws {
        let repoPath = self.localURL.path
        let branchName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var branchRef: OpaquePointer?
            defer { if let branchRef { git_reference_free(branchRef) } }
            let lookupCode = git_branch_lookup(&branchRef, repo, branchName, GIT_BRANCH_LOCAL)
            if lookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.branchNotFound(branchName)
            }
            try git2Check(lookupCode, context: "Lookup branch \(branchName)")

            if git_branch_is_head(branchRef) == 1 {
                throw LocalGitError.branchIsCurrent(branchName)
            }

            try git2Check(git_branch_delete(branchRef), context: "Delete branch \(branchName)")
        }.value
    }

    func mergeBranch(name: String, authorName: String, authorEmail: String) async throws -> MergeResult {
        let repoPath = self.localURL.path
        let branchName = name.trimmingCharacters(in: .whitespacesAndNewlines)

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            if try Self.hasUncommittedChanges(repo: repo) {
                throw LocalGitError.mergeBlockedByLocalChanges
            }

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")

            guard let headOid = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for merge"))
            }

            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headOidCopy = headOid.pointee
            try git2Check(
                git_commit_lookup(&headCommit, repo, &headOidCopy),
                context: "Lookup HEAD commit"
            )

            var sourceRef: OpaquePointer?
            defer { if let sourceRef { git_reference_free(sourceRef) } }
            var lookupCode = git_branch_lookup(&sourceRef, repo, branchName, GIT_BRANCH_LOCAL)
            if lookupCode == GIT_ENOTFOUND.rawValue {
                lookupCode = git_branch_lookup(&sourceRef, repo, branchName, GIT_BRANCH_REMOTE)
            }
            if lookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.branchNotFound(branchName)
            }
            try git2Check(lookupCode, context: "Lookup merge branch \(branchName)")

            guard let sourceOid = git_reference_target(sourceRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve source branch target for merge"))
            }

            var sourceCommit: OpaquePointer?
            defer { if let sourceCommit { git_commit_free(sourceCommit) } }
            var sourceOidCopy = sourceOid.pointee
            try git2Check(
                git_commit_lookup(&sourceCommit, repo, &sourceOidCopy),
                context: "Lookup source branch commit"
            )

            var annotatedSource: OpaquePointer?
            defer { if let annotatedSource { git_annotated_commit_free(annotatedSource) } }
            try git2Check(
                git_annotated_commit_from_ref(&annotatedSource, repo, sourceRef),
                context: "Create annotated source commit"
            )

            var analysis = git_merge_analysis_t(rawValue: 0)
            var preference = git_merge_preference_t(rawValue: 0)

            var theirHeads: [OpaquePointer?] = [annotatedSource]
            try theirHeads.withUnsafeMutableBufferPointer { buffer in
                try git2Check(
                    git_merge_analysis(&analysis, &preference, repo, buffer.baseAddress, 1),
                    context: "Analyze merge"
                )
            }

            if analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue != 0 {
                return MergeResult(
                    kind: .upToDate,
                    sourceBranch: branchName,
                    newCommitSHA: oidToHex(headOid)
                )
            }

            if analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue != 0 {
                try git2Check(
                    git_reset(repo, sourceCommit, GIT_RESET_HARD, nil),
                    context: "Fast-forward merge"
                )

                return MergeResult(
                    kind: .fastForwarded,
                    sourceBranch: branchName,
                    newCommitSHA: oidToHex(sourceOid)
                )
            }

            if analysis.rawValue & GIT_MERGE_ANALYSIS_NORMAL.rawValue == 0 {
                throw LocalGitError.libgit2(String(localized: "Merge analysis did not produce a supported strategy"))
            }

            // Compute the merge in-memory rather than calling git_merge.
            // git_merge runs an internal "would be overwritten" check that
            // diffs workdir against the merge result with no NFC/NFD
            // tolerance — on APFS that triggers false GIT_EINDEXDIRTY
            // failures even when status is clean. git_merge_commits skips
            // the workdir entirely and returns just the merged index, so
            // we can take it from here ourselves.
            var mergeOpts = git_merge_options()
            git_merge_options_init(&mergeOpts, UInt32(GIT_MERGE_OPTIONS_VERSION))
            mergeOpts.flags = UInt32(GIT_MERGE_FIND_RENAMES.rawValue)

            var mergedIndex: OpaquePointer?
            defer { if let mergedIndex { git_index_free(mergedIndex) } }
            try git2Check(
                git_merge_commits(&mergedIndex, repo, headCommit, sourceCommit, &mergeOpts),
                context: "Compute merge index"
            )

            // Open the repo's working index so we can replace its contents
            // with whatever git_merge_commits produced, conflicts or not.
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Open repo index")
            try git2Check(git_index_clear(index), context: "Clear repo index")

            let entryCount = git_index_entrycount(mergedIndex)
            for i in 0..<entryCount {
                if let entry = git_index_get_byindex(mergedIndex, i) {
                    try git2Check(git_index_add(index, entry), context: "Copy merge entry")
                }
            }
            try git2Check(git_index_write(index), context: "Write merge index")

            if git_index_has_conflicts(index) == 1 {
                // Manually mark the repo as in-merge so libgit2 reports
                // GIT_REPOSITORY_STATE_MERGE and our conflict UI activates.
                let gitDir = repoPath + "/.git"
                let mergeHeadFile = gitDir + "/MERGE_HEAD"
                let mergeMsgFile = gitDir + "/MERGE_MSG"
                let sourceHex = oidToHex(sourceOid)
                try? (sourceHex + "\n").write(
                    toFile: mergeHeadFile,
                    atomically: true,
                    encoding: .utf8
                )
                try? "Merge branch '\(branchName)'\n".write(
                    toFile: mergeMsgFile,
                    atomically: true,
                    encoding: .utf8
                )
                throw LocalGitError.mergeConflictsDetected
            }

            // Clean merge — push the merged tree out to the worktree and
            // record the merge commit. FORCE checkout is appropriate here
            // because hasUncommittedChanges already returned false, and
            // FORCE leaves untracked files alone.
            var checkoutOpts = git_checkout_options()
            git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            checkoutOpts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
            try git2Check(
                git_checkout_index(repo, index, &checkoutOpts),
                context: "Checkout merged index"
            )

            var treeOid = git_oid()
            try git2Check(git_index_write_tree(&treeOid, index), context: "Write merge tree")
            try git2Check(git_index_write(index), context: "Write merge index")

            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            try git2Check(git_tree_lookup(&tree, repo, &treeOid), context: "Lookup merge tree")

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            let commitMessage = "Merge branch '\(branchName)'"
            var mergeCommitOid = git_oid()
            var parents: [OpaquePointer?] = [headCommit, sourceCommit]
            try parents.withUnsafeMutableBufferPointer { buffer in
                try git2Check(
                    git_commit_create(
                        &mergeCommitOid,
                        repo,
                        "HEAD",
                        signature,
                        signature,
                        nil,
                        commitMessage,
                        tree,
                        2,
                        buffer.baseAddress
                    ),
                    context: "Create merge commit"
                )
            }

            try git2Check(git_repository_state_cleanup(repo), context: "Cleanup merge state")

            return MergeResult(
                kind: .mergeCommitted,
                sourceBranch: branchName,
                newCommitSHA: oidToHex(&mergeCommitOid)
            )
        }.value
    }

    func revertCommit(oid: String, message: String, authorName: String, authorEmail: String) async throws -> RevertResult {
        let repoPath = self.localURL.path
        let targetOIDString = oid.trimmingCharacters(in: .whitespacesAndNewlines)

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            if try Self.hasUncommittedChanges(repo: repo) {
                throw LocalGitError.revertBlockedByLocalChanges
            }

            var revertOID = git_oid()
            try targetOIDString.withCString { cOID in
                try git2Check(git_oid_fromstr(&revertOID, cOID), context: "Parse revert OID")
            }

            var revertCommit: OpaquePointer?
            defer { if let revertCommit { git_commit_free(revertCommit) } }
            var revertOIDCopy = revertOID
            try git2Check(git_commit_lookup(&revertCommit, repo, &revertOIDCopy), context: "Lookup revert target")

            var revertOpts = git_revert_options()
            git_revert_options_init(&revertOpts, UInt32(GIT_REVERT_OPTIONS_VERSION))
            revertOpts.checkout_opts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue

            let revertCode = git_revert(repo, revertCommit, &revertOpts)
            if revertCode != 0 && revertCode != GIT_EMERGECONFLICT.rawValue {
                try git2Check(revertCode, context: "Apply revert")
            }

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read revert index")

            if git_index_has_conflicts(index) == 1 {
                return RevertResult(kind: .conflicts, targetOID: targetOIDString, newCommitSHA: nil)
            }

            var treeOID = git_oid()
            try git2Check(git_index_write_tree(&treeOID, index), context: "Write revert tree")
            try git2Check(git_index_write(index), context: "Write revert index")

            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            try git2Check(git_tree_lookup(&tree, repo, &treeOID), context: "Lookup revert tree")

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD for revert commit")

            guard let headOID = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD during revert commit"))
            }

            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headOIDCopy = headOID.pointee
            try git2Check(git_commit_lookup(&headCommit, repo, &headOIDCopy), context: "Lookup HEAD commit for revert")

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            let fallbackSummary = git_commit_message(revertCommit)
                .map { String(cString: $0).components(separatedBy: .newlines).first ?? "" }
                ?? ""
            let commitMessage = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Revert \"\(fallbackSummary)\""
                : message

            var commitOID = git_oid()
            var parents: [OpaquePointer?] = [headCommit]
            try parents.withUnsafeMutableBufferPointer { buffer in
                try git2Check(
                    git_commit_create(
                        &commitOID,
                        repo,
                        "HEAD",
                        signature,
                        signature,
                        nil,
                        commitMessage,
                        tree,
                        1,
                        buffer.baseAddress
                    ),
                    context: "Create revert commit"
                )
            }

            if git_repository_state(repo) != Int32(GIT_REPOSITORY_STATE_NONE.rawValue) {
                try git2Check(git_repository_state_cleanup(repo), context: "Cleanup revert state")
            }

            return RevertResult(kind: .reverted, targetOID: targetOIDString, newCommitSHA: oidToHex(&commitOID))
        }.value
    }

    func completeMerge(message: String, authorName: String, authorEmail: String) async throws -> MergeFinalizeResult {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            guard git_repository_state(repo) == Int32(GIT_REPOSITORY_STATE_MERGE.rawValue) else {
                throw LocalGitError.noMergeInProgress
            }

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read merge index")

            if git_index_has_conflicts(index) == 1 {
                throw LocalGitError.mergeConflictsDetected
            }

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")

            guard let headOid = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD during merge finalize"))
            }

            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headOidCopy = headOid.pointee
            try git2Check(git_commit_lookup(&headCommit, repo, &headOidCopy), context: "Lookup HEAD commit")

            var mergeHeadOid = try Self.readMergeHeadOID(repo: repo)
            var mergeHeadCommit: OpaquePointer?
            defer { if let mergeHeadCommit { git_commit_free(mergeHeadCommit) } }
            try git2Check(git_commit_lookup(&mergeHeadCommit, repo, &mergeHeadOid), context: "Lookup MERGE_HEAD commit")

            var treeOid = git_oid()
            try git2Check(git_index_write_tree(&treeOid, index), context: "Write merge tree")
            try git2Check(git_index_write(index), context: "Write merge index")

            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            try git2Check(git_tree_lookup(&tree, repo, &treeOid), context: "Lookup merge tree")

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            let commitMessage = message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Merge commit"
                : message

            var commitOid = git_oid()
            var parents: [OpaquePointer?] = [headCommit, mergeHeadCommit]
            try parents.withUnsafeMutableBufferPointer { buffer in
                try git2Check(
                    git_commit_create(
                        &commitOid,
                        repo,
                        "HEAD",
                        signature,
                        signature,
                        nil,
                        commitMessage,
                        tree,
                        2,
                        buffer.baseAddress
                    ),
                    context: "Create merge commit"
                )
            }

            try git2Check(git_repository_state_cleanup(repo), context: "Cleanup merge state")

            return MergeFinalizeResult(newCommitSHA: oidToHex(&commitOid))
        }.value
    }

    func abortMerge() async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            guard git_repository_state(repo) == Int32(GIT_REPOSITORY_STATE_MERGE.rawValue) else {
                throw LocalGitError.noMergeInProgress
            }

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")

            guard let headOid = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD during merge abort"))
            }

            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headOidCopy = headOid.pointee
            try git2Check(git_commit_lookup(&headCommit, repo, &headOidCopy), context: "Lookup HEAD commit")

            try git2Check(git_reset(repo, headCommit, GIT_RESET_HARD, nil), context: "Reset working tree on merge abort")
            try git2Check(git_repository_state_cleanup(repo), context: "Cleanup merge state")
        }.value
    }

    func continueRebase(pat: String, authorName: String, authorEmail: String) async throws -> LocalPullResult {
        let repoPath = self.localURL.path
        let localURL = self.localURL

        let rebaseResult = try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            guard Self.isRebaseState(git_repository_state(repo)) else {
                throw LocalGitError.noRebaseInProgress
            }

            var oldHeadRef: OpaquePointer?
            defer { if let oldHeadRef { git_reference_free(oldHeadRef) } }
            try git2Check(git_repository_head(&oldHeadRef, repo), context: "Read HEAD before continuing rebase")
            guard let oldHeadOid = git_reference_target(oldHeadRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD before continuing rebase"))
            }
            var oldHeadOidCopy = oldHeadOid.pointee

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read rebase index")
            if git_index_has_conflicts(index) == 1 {
                throw LocalGitError.rebaseConflictsDetected
            }

            var rebaseOpts = git_rebase_options()
            git_rebase_options_init(&rebaseOpts, UInt32(GIT_REBASE_OPTIONS_VERSION))
            rebaseOpts.merge_options.flags = UInt32(GIT_MERGE_FIND_RENAMES.rawValue)
            rebaseOpts.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue

            var rebase: OpaquePointer?
            defer { if let rebase { git_rebase_free(rebase) } }
            try git2Check(git_rebase_open(&rebase, repo, &rebaseOpts), context: "Open rebase")

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            var commitOid = git_oid()
            let commitCode = git_rebase_commit(&commitOid, rebase, nil, signature, nil, nil)
            if commitCode == GIT_EUNMERGED.rawValue || commitCode == GIT_EMERGECONFLICT.rawValue {
                throw LocalGitError.rebaseConflictsDetected
            }
            if commitCode != GIT_EAPPLIED.rawValue {
                try git2Check(commitCode, context: "Commit resolved rebase change")
            }

            try Self.advanceRebase(repo: repo, rebase: rebase, signature: signature)

            var newHeadRef: OpaquePointer?
            defer { if let newHeadRef { git_reference_free(newHeadRef) } }
            try git2Check(git_repository_head(&newHeadRef, repo), context: "Read HEAD after continuing rebase")
            guard let newHeadOid = git_reference_target(newHeadRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD after continuing rebase"))
            }

            let changedPaths = try Self.changedPathsBetween(repo: repo, oldOID: &oldHeadOidCopy, newOID: newHeadOid)
            return (result: LocalPullResult(updated: true, newCommitSHA: oidToHex(newHeadOid)), changedPaths: changedPaths)
        }.value

        if rebaseResult.result.updated {
            let lfsResult = try await Self.hydrateLFSIfNeeded(
                localURL: localURL,
                pat: pat,
                candidatePaths: rebaseResult.changedPaths
            )
            if lfsResult.checkedOutCount > 0 {
                await DebugLogger.shared.info("lfs", "Hydrated Git LFS files after continuing rebase", detail: "\(lfsResult.checkedOutCount) files")
            }
        }

        return rebaseResult.result
    }

    func abortRebase() async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            guard Self.isRebaseState(git_repository_state(repo)) else {
                throw LocalGitError.noRebaseInProgress
            }

            var rebaseOpts = git_rebase_options()
            git_rebase_options_init(&rebaseOpts, UInt32(GIT_REBASE_OPTIONS_VERSION))

            var rebase: OpaquePointer?
            defer { if let rebase { git_rebase_free(rebase) } }
            try git2Check(git_rebase_open(&rebase, repo, &rebaseOpts), context: "Open rebase")
            try git2Check(git_rebase_abort(rebase), context: "Abort rebase")
        }.value
    }

    func conflictSession() async throws -> ConflictSession {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            let stateCode = git_repository_state(repo)
            let kind = Self.conflictSessionKind(from: UInt32(stateCode))
            let entries = (try? Self.statusEntries(repo: repo)) ?? []
            let unmerged = entries.filter { $0.isConflicted }.map(\.path).sorted()

            if kind == .none && unmerged.isEmpty {
                return .none
            }

            return ConflictSession(kind: kind, unmergedPaths: unmerged)
        }.value
    }

    func resolveConflict(path: String, strategy: ConflictResolutionStrategy) async throws {
        let repoPath = self.localURL.path
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)

        try await Task.detached {
            guard !trimmedPath.isEmpty else {
                throw LocalGitError.conflictPathNotFound(path)
            }

            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read index")

            let conflictPath = strdup(trimmedPath)!
            defer { free(conflictPath) }

            var ancestor: UnsafePointer<git_index_entry>?
            var ours: UnsafePointer<git_index_entry>?
            var theirs: UnsafePointer<git_index_entry>?
            let conflictLookupCode = git_index_conflict_get(&ancestor, &ours, &theirs, index, conflictPath)
            if conflictLookupCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.conflictPathNotFound(trimmedPath)
            }
            try git2Check(conflictLookupCode, context: "Lookup conflict entry for \(trimmedPath)")

            if strategy != .manual {
                let storage = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
                defer { storage.deallocate() }

                var checkoutOptions = git_checkout_options()
                git_checkout_options_init(&checkoutOptions, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))

                let resolutionFlag = strategy == .ours
                    ? GIT_CHECKOUT_USE_OURS.rawValue
                    : GIT_CHECKOUT_USE_THEIRS.rawValue
                checkoutOptions.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue | resolutionFlag

                makeStrarray(conflictPath, into: &checkoutOptions.paths, storage: storage)

                try git2Check(
                    git_checkout_index(repo, index, &checkoutOptions),
                    context: "Apply \(strategy.rawValue) resolution for \(trimmedPath)"
                )
            }

            try trimmedPath.withCString { cPath in
                let removeConflictCode = git_index_conflict_remove(index, cPath)
                if removeConflictCode != GIT_ENOTFOUND.rawValue {
                    try git2Check(removeConflictCode, context: "Remove conflict state for \(trimmedPath)")
                }

                try git2Check(git_index_add_bypath(index, cPath), context: "Stage resolved file \(trimmedPath)")
            }

            try git2Check(git_index_write(index), context: "Write index")
        }.value
    }

    func conflictDetail(path: String) async throws -> ConflictFileDetail {
        let repoPath = self.localURL.path
        let lookupPath = path.trimmingCharacters(in: .whitespacesAndNewlines)

        return try await Task.detached {
            guard !lookupPath.isEmpty else {
                throw LocalGitError.conflictPathNotFound(path)
            }

            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read index")

            var iterator: OpaquePointer?
            defer { if let iterator { git_index_conflict_iterator_free(iterator) } }
            try git2Check(
                git_index_conflict_iterator_new(&iterator, index),
                context: "Create conflict iterator"
            )

            // Walk every conflict triple in the index. A rename/rename can have
            // ancestor/ours/theirs at three different paths, so we accept a match
            // on any side. The `lookupPath` argument is whatever the UI displayed
            // — usually one of those paths.
            while true {
                var ancestorEntry: UnsafePointer<git_index_entry>?
                var oursEntry: UnsafePointer<git_index_entry>?
                var theirsEntry: UnsafePointer<git_index_entry>?
                let nextCode = git_index_conflict_next(
                    &ancestorEntry, &oursEntry, &theirsEntry, iterator
                )
                if nextCode == GIT_ITEROVER.rawValue { break }
                try git2Check(nextCode, context: "Iterate conflicts")

                let ancestorPath = ancestorEntry.flatMap { String(cString: $0.pointee.path) }
                let oursPath = oursEntry.flatMap { String(cString: $0.pointee.path) }
                let theirsPath = theirsEntry.flatMap { String(cString: $0.pointee.path) }

                let matches = [ancestorPath, oursPath, theirsPath].contains(lookupPath)
                guard matches else { continue }

                let ancestor = try Self.readConflictSide(repo: repo, entry: ancestorEntry)
                let ours = try Self.readConflictSide(repo: repo, entry: oursEntry)
                let theirs = try Self.readConflictSide(repo: repo, entry: theirsEntry)

                return ConflictFileDetail(
                    lookupPath: lookupPath,
                    ancestor: ancestor,
                    ours: ours,
                    theirs: theirs
                )
            }

            throw LocalGitError.conflictPathNotFound(lookupPath)
        }.value
    }

    func resolveConflictWithContent(
        path: String,
        content: Data,
        additionalPathsToRemove: [String]
    ) async throws {
        let repoPath = self.localURL.path
        let workdir = self.localURL.path
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let extras = additionalPathsToRemove
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != trimmedPath }

        try await Task.detached {
            guard !trimmedPath.isEmpty else {
                throw LocalGitError.conflictPathNotFound(path)
            }

            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read index")

            // Write the resolved bytes to the working tree, creating any missing
            // parent directories. The kept path may not exist on disk yet (e.g.
            // after `git_merge` left only conflict markers, or if the user is
            // picking a new filename for a rename/rename).
            let absoluteKeepPath = (workdir as NSString).appendingPathComponent(trimmedPath)
            let parent = (absoluteKeepPath as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true
            )
            try content.write(to: URL(fileURLWithPath: absoluteKeepPath), options: .atomic)

            // Clear conflict markers for every path involved in this conflict.
            // libgit2 keys conflicts by path, so a rename/rename has multiple
            // entries to clear (ancestor path + both rename targets).
            for clearPath in [trimmedPath] + extras {
                try clearPath.withCString { cPath in
                    let removeCode = git_index_conflict_remove(index, cPath)
                    if removeCode != 0 && removeCode != GIT_ENOTFOUND.rawValue {
                        try git2Check(removeCode, context: "Remove conflict for \(clearPath)")
                    }
                }
            }

            // Drop unwanted paths from the index and the working tree. For a
            // rename/rename where the user keeps only one filename, this deletes
            // the alternative on disk too so the resulting commit is clean.
            for extra in extras {
                try extra.withCString { cPath in
                    let removeCode = git_index_remove_bypath(index, cPath)
                    if removeCode != 0 && removeCode != GIT_ENOTFOUND.rawValue {
                        try git2Check(removeCode, context: "Remove index entry for \(extra)")
                    }
                }
                let absoluteExtra = (workdir as NSString).appendingPathComponent(extra)
                if FileManager.default.fileExists(atPath: absoluteExtra) {
                    try? FileManager.default.removeItem(atPath: absoluteExtra)
                }
            }

            // Stage the resolved file last so it is the canonical entry.
            try trimmedPath.withCString { cPath in
                try git2Check(
                    git_index_add_bypath(index, cPath),
                    context: "Stage resolved file \(trimmedPath)"
                )
            }

            try git2Check(git_index_write(index), context: "Write index")
        }.value
    }

    private static func ensureNoActiveConflict(
        repo: OpaquePointer?,
        index: OpaquePointer?
    ) throws {
        let hasRepositoryOperation = git_repository_state(repo) != Int32(GIT_REPOSITORY_STATE_NONE.rawValue)
        let hasUnmergedIndexEntries = git_index_has_conflicts(index) == 1
        guard !hasRepositoryOperation, !hasUnmergedIndexEntries else {
            throw LocalGitError.commitFailed(
                String(localized: "Resolve the active Git conflict before committing or pushing.")
            )
        }
    }

    /// Snapshot the checksum of the index file last read by this object.
    /// In-memory staging does not change it until the index is persisted.
    private static func indexChecksumHex(_ index: OpaquePointer?) throws -> String {
        guard let checksum = git_index_checksum(index) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
        }
        return oidToHex(checksum)
    }

    /// Acquire Git's cross-process index lock, then force-read a second index
    /// object from the real on-disk path. This preserves the caller's desired
    /// in-memory staging snapshot while detecting every writer that completed
    /// before lock acquisition, independent of cached mtime/size metadata. A
    /// later writer sees `<index>.lock` and cannot enter. The returned lock must
    /// span the guarded mutation.
    /// `journal`: the caller's locked section, if the lock is held across one
    /// (commit). Otherwise the lock isn't journaled (`GitIndexFileLock.init`).
    private static func lockUnchangedIndex(
        repo: OpaquePointer?,
        index: OpaquePointer?,
        baselineChecksum: String,
        journal: GitOwnLockJournal.Section? = nil
    ) throws -> GitIndexFileLock {
        let lock = try GitIndexFileLock(index: index, journal: journal)
        do {
            guard let rawPath = git_index_path(index) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
            }
            var diskIndex: OpaquePointer?
            defer { if let diskIndex { git_index_free(diskIndex) } }
            try git2Check(git_index_open(&diskIndex, rawPath), context: "Open locked on-disk index")
            try git2Check(git_index_read(diskIndex, 1), context: "Refresh locked on-disk index")
            try ensureNoActiveConflict(repo: repo, index: diskIndex)
            guard try indexChecksumHex(diskIndex) == baselineChecksum else {
                throw LocalGitError.commitFailed(
                    String(localized: "Could not stage all local file changes before push.")
                )
            }
            return lock
        } catch {
            lock.release()
            throw error
        }
    }

    private static func ensureCurrentBranch(repo: OpaquePointer?, expected: String) throws {
        var head: OpaquePointer?
        defer { if let head { git_reference_free(head) } }
        try git2Check(git_repository_head(&head, repo), context: "Re-read HEAD branch")
        let actual = git_reference_shorthand(head).map { String(cString: $0) } ?? ""
        guard actual == expected else {
            throw LocalGitError.wrongBranch(expected: expected, actual: actual)
        }
    }

    private static func ensureCurrentBranch(
        repo: OpaquePointer?,
        expected branch: String,
        target expectedOID: inout git_oid
    ) throws {
        var head: OpaquePointer?
        defer { if let head { git_reference_free(head) } }
        try git2Check(git_repository_head(&head, repo), context: "Re-read HEAD branch target")
        let actual = git_reference_shorthand(head).map { String(cString: $0) } ?? ""
        guard actual == branch else {
            throw LocalGitError.wrongBranch(expected: branch, actual: actual)
        }
        guard let actualOID = git_reference_target(head),
              git_oid_equal(actualOID, &expectedOID) != 0 else {
            throw LocalGitError.pushFailed(
                String(localized: "The local branch changed before push. Publication was stopped.")
            )
        }
    }

    private static func oid(hex: String, context: String) throws -> git_oid {
        var oid = git_oid()
        let code = hex.withCString { git_oid_fromstr(&oid, $0) }
        try git2Check(code, context: context)
        return oid
    }

    private static func remoteIdentity(_ remote: OpaquePointer?) throws -> GitRemoteIdentity {
        guard let rawFetchURL = git_remote_url(remote) else {
            throw LocalGitError.pushFailed(
                String(localized: "The origin remote changed before push. Publication was stopped.")
            )
        }
        let fetchURL = String(cString: rawFetchURL)
        let pushURL = git_remote_pushurl(remote).map { String(cString: $0) } ?? fetchURL
        return GitRemoteIdentity(fetchURL: fetchURL, pushURL: pushURL)
    }

    private static func originIdentity(repo: OpaquePointer?) throws -> GitRemoteIdentity {
        var remote: OpaquePointer?
        defer { if let remote { git_remote_free(remote) } }
        let code = git_remote_lookup(&remote, repo, "origin")
        guard code == 0 else {
            throw LocalGitError.pushFailed(String(localized: "No remote 'origin' configured."))
        }
        return try remoteIdentity(remote)
    }

    /// Callers that pass an address themselves (clone, connection check) have
    /// already named the server; repositories on disk never have this fallback.
    private static func payload(_ payload: String, scopedIfNeededTo remoteURL: String) -> String {
        let credentials = GitRemoteCredentials.fromTransportPayload(payload)
        guard credentials.method != .none, credentials.savedRemoteURL == nil else { return payload }
        return credentials.scoped(to: remoteURL).transportPayload
    }

    /// Stops before any contact when origin pushes to a server other than the
    /// saved one. `.git/config` can come with a shared folder or be edited by
    /// another app, so it can't decide where commits and credentials go.
    private static func ensurePushServerAllowed(repo: OpaquePointer?, pat: String) throws {
        // Without an origin the push itself reports that.
        guard let pushURL = originPushURL(repo: repo) else { return }
        guard GitRemoteCredentials.fromTransportPayload(pat).mayPush(to: pushURL) else {
            throw LocalGitError.remoteServerNotApproved(
                GitRemoteEndpoint(pushURL)?.description ?? String(localized: "an address that can't be read")
            )
        }
    }

    /// Where origin pushes, as git resolves it (`pushurl`, else `url`).
    private static func originPushURL(repo: OpaquePointer?) -> String? {
        var remote: OpaquePointer?
        defer { if let remote { git_remote_free(remote) } }
        guard git_remote_lookup(&remote, repo, "origin") == 0 else { return nil }
        return pushURL(of: remote)
    }

    private static func pushURL(of remote: OpaquePointer?) -> String? {
        (git_remote_pushurl(remote) ?? git_remote_url(remote)).map { String(cString: $0) }
    }

    static func readOriginPushURL(at url: URL) -> String? {
        _ = initOnce
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        guard git_repository_open_ext(&repo, url.path, UInt32(GIT_REPOSITORY_OPEN_NO_SEARCH.rawValue), nil) == 0 else { return nil }
        return originPushURL(repo: repo)
    }

    private static func ensureRemoteIdentity(
        _ remote: OpaquePointer?,
        matches expectation: PushSafetyExpectation?
    ) throws {
        guard let expectation else { return }
        guard try remoteIdentity(remote) == expectation.remoteIdentity else {
            throw LocalGitError.pushFailed(
                String(localized: "The origin remote changed before push. Publication was stopped.")
            )
        }
    }

    private static func ensureNoUnstagedWorktreeChanges(repo: OpaquePointer?) throws {
        let entries = try statusEntries(repo: repo)
        guard !entries.contains(where: { $0.workTreeStatus != nil }) else {
            throw LocalGitError.commitFailed(
                String(localized: "Could not stage all local file changes before push.")
            )
        }
    }

    func commitLocal(
        message: String,
        authorName: String,
        authorEmail: String
    ) async throws -> String {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            // Never record pre-pull file versions over HEAD: that silently
            // reverts the incoming changes on the remote (issue #130).
            if let pending = try? PendingCheckoutInspector.inspect(repo: repo), !pending.staleIndexPaths.isEmpty {
                throw LocalGitError.pullNotFinished(paths: pending.staleIndexPaths)
            }
            let baselineIndexChecksum = try Self.indexChecksumHex(index)

            guard try Self.hasStagedChanges(repo: repo, index: index) else {
                throw LocalGitError.noChanges
            }

            let indexLock = try Self.lockUnchangedIndex(
                repo: repo,
                index: index,
                baselineChecksum: baselineIndexChecksum
            )
            defer { indexLock.release() }

            var treeOid = git_oid()
            try git2Check(git_index_write_tree(&treeOid, index), context: "Write tree from index")

            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            try git2Check(git_tree_lookup(&tree, repo, &treeOid), context: "Lookup tree")

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            var parentCommit: OpaquePointer?
            defer { if let parentCommit { git_commit_free(parentCommit) } }

            let headCode = git_repository_head(&headRef, repo)
            if headCode == 0 {
                guard let headOid = git_reference_target(headRef) else {
                    throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for commit"))
                }
                var headOidCopy = headOid.pointee
                try git2Check(
                    git_commit_lookup(&parentCommit, repo, &headOidCopy),
                    context: "Lookup HEAD commit"
                )
            } else if headCode != GIT_EUNBORNBRANCH.rawValue && headCode != GIT_ENOTFOUND.rawValue {
                try git2Check(headCode, context: "Read HEAD")
            }

            var sig: UnsafeMutablePointer<git_signature>?
            defer { if let sig { git_signature_free(sig) } }
            try createGitSignature(&sig, authorName: authorName, authorEmail: authorEmail)

            var commitOid = git_oid()
            if let parentCommit {
                var parents: [OpaquePointer?] = [parentCommit]
                try parents.withUnsafeMutableBufferPointer { buf in
                    try git2Check(
                        git_commit_create(
                            &commitOid, repo, "HEAD",
                            sig, sig,
                            nil,
                            message,
                            tree,
                            1,
                            buf.baseAddress
                        ),
                        context: "Create commit"
                    )
                }
            } else {
                try git2Check(
                    git_commit_create(
                        &commitOid, repo, "HEAD",
                        sig, sig,
                        nil,
                        message,
                        tree,
                        0,
                        nil
                    ),
                    context: "Create initial commit"
                )
            }

            return oidToHex(&commitOid)
        }.value
    }

    /// Read one stage of an index conflict into a `ConflictFileSide`. Caps
    /// content at `conflictBlobByteCap` so a runaway binary doesn't blow up
    /// memory; oversized blobs come back with `content == nil`.
    private static func readConflictSide(
        repo: OpaquePointer?,
        entry: UnsafePointer<git_index_entry>?
    ) throws -> ConflictFileSide? {
        guard let entry else { return nil }

        let entryPath = String(cString: entry.pointee.path)
        var oidCopy = entry.pointee.id
        let oidString = oidToHex(&oidCopy)

        var blob: OpaquePointer?
        defer { if let blob { git_blob_free(blob) } }
        try git2Check(
            git_blob_lookup(&blob, repo, &oidCopy),
            context: "Lookup conflict blob for \(entryPath)"
        )

        let isBinary = git_blob_is_binary(blob) == 1
        let rawSize = git_blob_rawsize(blob)
        let size = Int(clamping: rawSize)

        var content: Data? = nil
        if size <= conflictBlobByteCap, let raw = git_blob_rawcontent(blob), size > 0 {
            content = Data(bytes: raw, count: size)
        } else if size == 0 {
            content = Data()
        }

        return ConflictFileSide(
            path: entryPath,
            oid: oidString,
            isBinary: isBinary,
            content: content
        )
    }

    private static let conflictBlobByteCap = 2 * 1024 * 1024

    // MARK: - Diff

    func unifiedDiff(path: String?) async throws -> UnifiedDiffResult {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var options = git_diff_options()
            git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
            options.flags = UInt32(GIT_DIFF_INCLUDE_UNTRACKED.rawValue)
                | UInt32(GIT_DIFF_RECURSE_UNTRACKED_DIRS.rawValue)
                | UInt32(GIT_DIFF_SHOW_UNTRACKED_CONTENT.rawValue)

            // Do NOT use a pathspec here. libgit2 pathspec matching is
            // byte-exact, so an NFC pathspec never matches an NFD filename
            // on APFS (and vice-versa). Instead we compute the full diff
            // and filter the results in Swift using NFC-normalised comparison,
            // which correctly handles Korean/CJK filenames on all Apple
            // filesystems. The full diff is cheap for typical vault sizes.

            let headTree = try Self.headTreeForDiff(repo: repo)
            defer { if let headTree { git_tree_free(headTree) } }

            var diff: OpaquePointer?
            try git2Check(
                git_diff_tree_to_workdir_with_index(&diff, repo, headTree, &options),
                context: "Create HEAD-to-workdir diff"
            )
            guard let diff else { return .empty }
            defer { git_diff_free(diff) }

            var findOptions = git_diff_find_options()
            git_diff_find_options_init(&findOptions, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION))
            _ = git_diff_find_similar(diff, &findOptions)

            let collector = DiffPrintCollector()
            let collectorPtr = Unmanaged.passRetained(collector).toOpaque()
            defer { Unmanaged<DiffPrintCollector>.fromOpaque(collectorPtr).release() }

            try git2Check(
                git_diff_print(diff, GIT_DIFF_FORMAT_PATCH, diffPrintCallback, collectorPtr),
                context: "Render unified diff"
            )

            let rawPatch = collector.output
            let patchChunks = Self.splitPatchByFile(rawPatch)

            let deltaCount = Int(git_diff_num_deltas(diff))
            var files: [GitFileDiff] = []
            files.reserveCapacity(deltaCount)

            // NFC-normalise the requested path once for Unicode-safe comparison.
            // This lets a single-file diff request find files regardless of
            // whether the git objects use NFC and the filesystem uses NFD (or
            // vice-versa), which is the common case for Korean/CJK filenames
            // on Apple platforms.
            let requestedNFC = path?.precomposedStringWithCanonicalMapping

            for i in 0..<deltaCount {
                guard let delta = git_diff_get_delta(diff, i)?.pointee else { continue }

                let oldPath = delta.old_file.path.map { String(cString: $0) }
                let newPath = delta.new_file.path.map { String(cString: $0) }
                let filePath = newPath ?? oldPath ?? "<unknown>"
                let patch = i < patchChunks.count ? patchChunks[i] : ""

                // When a specific path was requested, skip files that don't
                // match — using NFC-normalised comparison so that NFC/NFD
                // variants of the same filename are treated as equal.
                if let requested = requestedNFC {
                    let fileNFC = filePath.precomposedStringWithCanonicalMapping
                    let oldNFC  = oldPath?.precomposedStringWithCanonicalMapping ?? ""
                    guard fileNFC == requested || oldNFC == requested else { continue }
                }

                files.append(
                    GitFileDiff(
                        path: filePath,
                        oldPath: oldPath,
                        newPath: newPath,
                        changeType: Self.diffChangeType(from: delta.status),
                        isBinary: patch.contains("Binary files"),
                        patch: patch
                    )
                )
            }

            return UnifiedDiffResult(files: files, rawPatch: rawPatch)
        }.value
    }

    /// Stage all worktree changes (adds/modifies/deletes) like `git add -A`.
    ///
    /// We combine `git_index_add_all` (captures new/untracked + modified files)
    /// and `git_index_update_all` (captures tracked-file deletions) so callback
    /// pushes can atomically include rename/create/delete operations without
    /// relying on rename detection timing.
    func lfsAutoTrackingCandidates(paths: [String]? = nil) async throws -> [GitLFSAutoTrackingCandidate] {
        let repositoryURL = self.localURL
        return try await Task.detached {
            try GitLFSService.autoTrackingCandidates(repositoryURL: repositoryURL, candidatePaths: paths)
        }.value
    }

    func stageAll() async throws {
        try await stageAll(lfsAutoTrack: false)
    }

    func stageAll(lfsAutoTrack: Bool) async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            let baselineIndexChecksum = try Self.indexChecksumHex(index)

            try git2Check(
                git_index_add_all(index, nil, UInt32(GIT_INDEX_ADD_DEFAULT.rawValue), nil, nil),
                context: "Stage all added/modified files"
            )

            try git2Check(
                git_index_update_all(index, nil, nil, nil),
                context: "Stage tracked deletions/modifications"
            )

            try GitLFSService.cleanAndStageLFSFiles(
                repo: repo,
                index: index,
                // Git's add/update passes already chose legitimate tracked or
                // non-ignored paths. LFS must not enumerate and re-add ignored
                // files that those passes deliberately omitted.
                candidatePaths: Self.indexPaths(index: index),
                autoTrackingPolicy: lfsAutoTrack ? .default : .disabled
            )

            // `git_index_add_all` collapses conflict stages in memory. Acquire
            // Git's index lock before the final refresh/checksum comparison and
            // keep it through the atomic replacement, so an external conflict
            // can be neither missed nor overwritten.
            self.stageAllBeforeWrite?()
            let indexLock = try Self.lockUnchangedIndex(
                repo: repo,
                index: index,
                baselineChecksum: baselineIndexChecksum
            )
            defer { indexLock.release() }
            self.stageAllAfterIndexLock?()
            try indexLock.prepare(index: index)
            try indexLock.commitPreparedIndex()
        }.value
    }

    func stage(path: String) async throws {
        try await stage(path: path, oldPath: nil, lfsAutoTrack: false)
    }

    func unstage(path: String) async throws {
        try await unstage(path: path, oldPath: nil)
    }

    func stage(path: String, oldPath: String?) async throws {
        try await stage(path: path, oldPath: oldPath, lfsAutoTrack: false)
    }

    func stage(path: String, oldPath: String?, lfsAutoTrack: Bool) async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            let baselineIndexChecksum = try Self.indexChecksumHex(index)

            // Try to add the file first. If it no longer exists on disk
            // (deletion, rename, or move), `git_index_add_bypath` returns
            // GIT_ENOTFOUND — fall back to `git_index_remove_bypath` so the
            // removal is recorded in the index. This also closes the TOCTOU
            // window of checking file existence before calling add_bypath.
            try path.withCString { cPath in
                let addCode = git_index_add_bypath(index, cPath)
                if addCode == GIT_ENOTFOUND.rawValue {
                    let removeCode = git_index_remove_bypath(index, cPath)
                    // GIT_ENOTFOUND on remove means the path was never tracked —
                    // nothing to stage, not a real error.
                    if removeCode != GIT_ENOTFOUND.rawValue {
                        try git2Check(removeCode, context: "Stage deletion of \(path)")
                    }
                } else {
                    try git2Check(addCode, context: "Stage \(path)")
                }
            }

            // For a rename, also drop the old path from the index. Without
            // this, the commit keeps the HEAD blob at the old path alongside
            // the newly-added blob at the new path.
            if let oldPath, oldPath != path {
                try oldPath.withCString { cOldPath in
                    let removeCode = git_index_remove_bypath(index, cOldPath)
                    if removeCode != 0 && removeCode != GIT_ENOTFOUND.rawValue {
                        try git2Check(removeCode, context: "Stage removal of renamed old path \(oldPath)")
                    }
                }
            }

            try GitLFSService.cleanAndStageLFSFiles(
                repo: repo,
                index: index,
                candidatePaths: [path],
                autoTrackingPolicy: lfsAutoTrack ? .default : .disabled
            )

            let indexLock = try Self.lockUnchangedIndex(
                repo: repo,
                index: index,
                baselineChecksum: baselineIndexChecksum
            )
            defer { indexLock.release() }
            try indexLock.prepare(index: index)
            try indexLock.commitPreparedIndex()
        }.value
    }

    func unstage(path: String, oldPath: String?) async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }

            var targetObject: OpaquePointer?
            defer { if let targetObject { git_object_free(targetObject) } }

            let headCode = git_repository_head(&headRef, repo)
            if headCode == 0 {
                guard let oid = git_reference_target(headRef) else {
                    throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD while unstaging"))
                }
                try git2Check(
                    git_object_lookup(&targetObject, repo, oid, GIT_OBJECT_ANY),
                    context: "Lookup HEAD object"
                )
            } else if headCode != GIT_EUNBORNBRANCH.rawValue && headCode != GIT_ENOTFOUND.rawValue {
                try git2Check(headCode, context: "Read HEAD for unstage")
            }

            // For a renamed entry, also reset the old path so HEAD's blob is
            // restored at its original name — otherwise unstaging leaves the
            // old path missing from the index.
            var paths: [String] = [path]
            if let oldPath, oldPath != path {
                paths.append(oldPath)
            }

            let cStrings = paths.map { strdup($0)! }
            let storage = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: cStrings.count)
            defer {
                for cString in cStrings { free(cString) }
                storage.deallocate()
            }
            for (index, cString) in cStrings.enumerated() {
                storage.advanced(by: index).pointee = cString
            }

            var pathspec = git_strarray()
            pathspec.strings = storage
            pathspec.count = cStrings.count

            try git2Check(
                git_reset_default(repo, targetObject, &pathspec),
                context: "Unstage \(path)"
            )
        }.value
    }

    func discardChanges(path: String) async throws {
        try await performDiscardChanges(path: path)
    }

    /// Brings files that a previous update left behind HEAD up to date, without
    /// touching files changed on this device (issue #130).
    func finishPendingCheckout() async throws -> PendingCheckoutCompletion {
        let repoPath = self.localURL.path
        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")
            Self.setPrecomposeUnicode(repo: repo)
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            return try PendingCheckoutInspector.finish(repo: repo)
        }.value
    }

    func discardAllChanges() async throws {
        try await performDiscardChanges(path: nil)
    }

    private func performDiscardChanges(path: String?) async throws {
        let localURL = self.localURL
        let cancellationSignal = LocalGitCancellationSignal()
        try await withTaskCancellationHandler {
            try await Task.detached {
                try cancellationSignal.checkCancellation()
                var repo: OpaquePointer?
                defer { if let repo { git_repository_free(repo) } }
                try git2Check(git_repository_open(&repo, localURL.path), context: "Open repo")

                var index: OpaquePointer?
                defer { if let index { git_index_free(index) } }
                try git2Check(git_repository_index(&index, repo), context: "Get index")

                // git_reset(HARD) checks the index lock only after touching the
                // worktree. Acquire it first and wait briefly for another Git
                // client, without ever deleting that client's lock.
                let indexLock = try await GitIndexFileLock.acquire(
                    index: index, waitTimeout: 2, cancellationSignal: cancellationSignal, journalsItself: true
                )
                defer { indexLock.release() }
                try cancellationSignal.checkCancellation()
                try git2Check(git_index_read(index, 1), context: "Refresh index for discard")

                var headRef: OpaquePointer?
                defer { if let headRef { git_reference_free(headRef) } }
                var headCommit: OpaquePointer?
                defer { if let headCommit { git_commit_free(headCommit) } }
                var headTree: OpaquePointer?
                defer { if let headTree { git_tree_free(headTree) } }
                let headCode = git_repository_head(&headRef, repo)
                if headCode == 0 {
                    guard let headOID = git_reference_target(headRef) else {
                        throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for discard all"))
                    }
                    var oid = headOID.pointee
                    try git2Check(git_commit_lookup(&headCommit, repo, &oid), context: "Lookup HEAD for discard")
                    try git2Check(git_commit_tree(&headTree, headCommit), context: "Read HEAD tree for discard")
                } else if headCode != GIT_EUNBORNBRANCH.rawValue && headCode != GIT_ENOTFOUND.rawValue {
                    try git2Check(headCode, context: "Read HEAD for discard")
                }

                var opts = git_checkout_options()
                git_checkout_options_init(&opts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
                // The guarded index is refreshed above. Checkout may update its
                // in-memory entries, but must not re-lock/write the shared index.
                opts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue |
                    GIT_CHECKOUT_NO_REFRESH.rawValue | GIT_CHECKOUT_DONT_WRITE_INDEX.rawValue |
                    GIT_CHECKOUT_DISABLE_PATHSPEC_MATCH.rawValue

                if let path {
                    var headEntry: OpaquePointer?
                    defer { if let headEntry { git_tree_entry_free(headEntry) } }
                    if let headTree {
                        let code = path.withCString { git_tree_entry_bypath(&headEntry, headTree, $0) }
                        if code != GIT_ENOTFOUND.rawValue {
                            try git2Check(code, context: "Find HEAD entry for \(path)")
                        }
                    }
                    try path.withCString { cPath in
                        if let headEntry, let oid = git_tree_entry_id(headEntry) {
                            var entry = git_index_entry()
                            entry.path = cPath
                            entry.id = oid.pointee
                            entry.mode = git_tree_entry_filemode(headEntry).rawValue
                            try git2Check(git_index_add(index, &entry), context: "Restore index entry for \(path)")
                        } else {
                            let code = git_index_remove_bypath(index, cPath)
                            if code != GIT_ENOTFOUND.rawValue {
                                try git2Check(code, context: "Remove index entry for \(path)")
                            }
                        }
                    }
                    // Serialize before touching files so a preparation failure
                    // leaves both the shared index and the worktree unchanged.
                    try indexLock.prepare(index: index)
                    try cancellationSignal.checkCancellation()
                    if headEntry != nil {
                        let cString = strdup(path)!
                        let storage = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
                        defer { free(cString); storage.deallocate() }
                        makeStrarray(cString, into: &opts.paths, storage: storage)
                        try git2Check(git_checkout_tree(repo, headTree, &opts), context: "Discard changes in \(path)")
                    } else {
                        let fileURL = localURL.appendingPathComponent(path)
                        if FileManager.default.fileExists(atPath: fileURL.path) {
                            try FileManager.default.removeItem(at: fileURL)
                        }
                    }
                    try indexLock.commitPreparedIndex()
                } else {
                    var targetIndex: OpaquePointer?
                    defer { if let targetIndex { git_index_free(targetIndex) } }
                    try git2Check(git_index_new(&targetIndex), context: "Create discard index")
                    try git2Check(git_index_set_version(targetIndex, git_index_version(index)), context: "Preserve index version")
                    let capabilities = git_index_caps(index)
                    if capabilities >= 0 {
                        try git2Check(git_index_set_caps(targetIndex, capabilities), context: "Preserve index capabilities")
                    }
                    if let headTree {
                        try git2Check(git_index_read_tree(targetIndex, headTree), context: "Restore index to HEAD")
                    }
                    try indexLock.prepare(index: targetIndex)
                    try cancellationSignal.checkCancellation()
                    if let headTree {
                        opts.checkout_strategy |= GIT_CHECKOUT_REMOVE_UNTRACKED.rawValue
                        try git2Check(git_checkout_tree(repo, headTree, &opts), context: "Discard all changes")
                    }
                    // On an unborn branch, preserve the existing behavior:
                    // clear staging, since there is no committed tree to restore.
                    try indexLock.commitPreparedIndex()
                    if headTree != nil {
                        try git2Check(git_repository_state_cleanup(repo), context: "Clean up discarded Git operation")
                    }
                }
            }.value
        } onCancel: {
            cancellationSignal.cancel()
        }
    }

    // MARK: - Stash

    func listStashes() async throws -> [GitStashEntry] {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            let collector = StashListCollector()
            let collectorPtr = Unmanaged.passRetained(collector).toOpaque()
            defer { Unmanaged<StashListCollector>.fromOpaque(collectorPtr).release() }

            try git2Check(
                git_stash_foreach(repo, stashForeachCallback, collectorPtr),
                context: "List stashes"
            )

            return collector.entries
        }.value
    }

    func saveStash(message: String, authorName: String, authorEmail: String, includeUntracked: Bool) async throws -> GitStashEntry {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var signature: UnsafeMutablePointer<git_signature>?
            defer { if let signature { git_signature_free(signature) } }
            try createGitSignature(&signature, authorName: authorName, authorEmail: authorEmail)

            var stashOID = git_oid()
            let flags: UInt32 = includeUntracked
                ? UInt32(GIT_STASH_INCLUDE_UNTRACKED.rawValue)
                : UInt32(GIT_STASH_DEFAULT.rawValue)
            let stashCode = git_stash_save(&stashOID, repo, signature, message, flags)
            if stashCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.stashNothingToSave
            }
            try git2Check(stashCode, context: "Save stash")

            let entries = try await self.listStashes()
            let stashOIDHex = oidToHex(&stashOID)
            if let match = entries.first(where: { $0.oid == stashOIDHex }) {
                return match
            }

            return GitStashEntry(index: 0, oid: stashOIDHex, message: message)
        }.value
    }

    func applyStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var options = git_stash_apply_options()
            git_stash_apply_options_init(&options, UInt32(GIT_STASH_APPLY_OPTIONS_VERSION))
            options.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
            if reinstateIndex {
                options.flags = UInt32(GIT_STASH_APPLY_REINSTATE_INDEX.rawValue)
            }

            let applyCode = git_stash_apply(repo, index, &options)
            if applyCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.stashNotFound(index)
            }
            if applyCode == GIT_EMERGECONFLICT.rawValue {
                return StashApplyResult(kind: .conflicts, index: index)
            }
            try git2Check(applyCode, context: "Apply stash")

            return StashApplyResult(kind: .applied, index: index)
        }.value
    }

    func popStash(index: Int, reinstateIndex: Bool) async throws -> StashApplyResult {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var options = git_stash_apply_options()
            git_stash_apply_options_init(&options, UInt32(GIT_STASH_APPLY_OPTIONS_VERSION))
            options.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
            if reinstateIndex {
                options.flags = UInt32(GIT_STASH_APPLY_REINSTATE_INDEX.rawValue)
            }

            let popCode = git_stash_pop(repo, index, &options)
            if popCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.stashNotFound(index)
            }
            if popCode == GIT_EMERGECONFLICT.rawValue {
                return StashApplyResult(kind: .conflicts, index: index)
            }
            try git2Check(popCode, context: "Pop stash")

            return StashApplyResult(kind: .applied, index: index)
        }.value
    }

    func dropStash(index: Int) async throws {
        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            let dropCode = git_stash_drop(repo, index)
            if dropCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.stashNotFound(index)
            }
            try git2Check(dropCode, context: "Drop stash")
        }.value
    }

    // MARK: - Tags

    func listTags() async throws -> [GitTag] {
        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var tagNames = git_strarray()
            defer { git_strarray_free(&tagNames) }
            try git2Check(git_tag_list(&tagNames, repo), context: "List tags")

            var tags: [GitTag] = []
            for i in 0..<tagNames.count {
                guard let rawName = tagNames.strings[i] else { continue }
                let shortName = String(cString: rawName)
                let refName = "refs/tags/\(shortName)"

                // Resolve the tag reference
                var ref: OpaquePointer?
                defer { if let ref { git_reference_free(ref) } }
                guard git_reference_lookup(&ref, repo, refName) == 0,
                      let refOIDPtr = git_reference_target(ref) else { continue }

                let refOID = oidToHex(refOIDPtr)

                // Peel to the underlying commit for targetOID
                var peeledObj: OpaquePointer?
                defer { if let peeledObj { git_object_free(peeledObj) } }
                guard git_reference_peel(&peeledObj, ref, GIT_OBJECT_COMMIT) == 0 else { continue }
                let targetOID = oidToHex(git_object_id(peeledObj))

                // Determine if the ref points to a tag object (annotated) or a commit (lightweight)
                var pointedObj: OpaquePointer?
                defer { if let pointedObj { git_object_free(pointedObj) } }
                var mutableOID = refOIDPtr.pointee
                if git_object_lookup(&pointedObj, repo, &mutableOID, GIT_OBJECT_ANY) == 0,
                   git_object_type(pointedObj) == GIT_OBJECT_TAG {
                    // Annotated tag — extract message
                    var tagObj: OpaquePointer?
                    defer { if let tagObj { git_tag_free(tagObj) } }
                    let message: String?
                    if git_tag_lookup(&tagObj, repo, &mutableOID) == 0, let tagObj {
                        message = git_tag_message(tagObj).map { String(cString: $0) }
                            .map { $0.trimmingCharacters(in: .newlines) }
                    } else {
                        message = nil
                    }
                    tags.append(GitTag(name: refName, oid: refOID, kind: .annotated, message: message, targetOID: targetOID))
                } else {
                    // Lightweight tag
                    tags.append(GitTag(name: refName, oid: refOID, kind: .lightweight, message: nil, targetOID: targetOID))
                }
            }
            return tags.sorted { $0.shortName.localizedCaseInsensitiveCompare($1.shortName) == .orderedAscending }
        }.value
    }

    func createTag(name: String, targetOID: String?, message: String?, authorName: String, authorEmail: String) async throws -> GitTag {
        if let issue = GitTagName.validationMessage(name) { throw LocalGitError.libgit2(issue) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        let repoPath = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            // Resolve target: HEAD if no targetOID provided
            var targetObj: OpaquePointer?
            defer { if let targetObj { git_object_free(targetObj) } }

            if let targetOID, !targetOID.isEmpty {
                var oid = git_oid()
                try git2Check(git_oid_fromstr(&oid, targetOID), context: "Parse target OID")
                try git2Check(git_object_lookup(&targetObj, repo, &oid, GIT_OBJECT_COMMIT), context: "Lookup target commit")
            } else {
                try git2Check(git_revparse_single(&targetObj, repo, "HEAD"), context: "Resolve HEAD for tag")
            }

            var tagOid = git_oid()
            let refName = "refs/tags/\(name)"

            if let msg = message, !msg.isEmpty {
                // Annotated tag
                var sig: UnsafeMutablePointer<git_signature>?
                defer { if let sig { git_signature_free(sig) } }
                try createGitSignature(&sig, authorName: authorName, authorEmail: authorEmail)

                let createCode = git_tag_create(&tagOid, repo, name, targetObj, sig, msg, 0)
                if createCode == GIT_EEXISTS.rawValue {
                    throw LocalGitError.tagAlreadyExists(name)
                }
                try git2Check(createCode, context: "Create annotated tag")

                let targetOIDHex = oidToHex(git_object_id(targetObj))
                return GitTag(name: refName, oid: oidToHex(&tagOid), kind: .annotated, message: msg, targetOID: targetOIDHex)
            } else {
                // Lightweight tag
                let createCode = git_tag_create_lightweight(&tagOid, repo, name, targetObj, 0)
                if createCode == GIT_EEXISTS.rawValue {
                    throw LocalGitError.tagAlreadyExists(name)
                }
                try git2Check(createCode, context: "Create lightweight tag")

                let targetOIDHex = oidToHex(git_object_id(targetObj))
                return GitTag(name: refName, oid: oidToHex(&tagOid), kind: .lightweight, message: nil, targetOID: targetOIDHex)
            }
        }.value
    }

    func deleteTag(name: String) async throws {
        if let issue = GitTagName.validationMessage(name) { throw LocalGitError.libgit2(issue) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            let deleteCode = git_tag_delete(repo, name)
            if deleteCode == GIT_ENOTFOUND.rawValue {
                throw LocalGitError.tagNotFound(name)
            }
            try git2Check(deleteCode, context: "Delete tag")
        }.value
    }

    func pushTag(name: String, pat: String) async throws {
        if let issue = GitTagName.validationMessage(name) { throw LocalGitError.libgit2(issue) }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        let repoPath = self.localURL.path

        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")
            try Self.ensurePushServerAllowed(repo: repo, pat: pat)

            // Resolve the local tag OID up front so we have something to
            // compare the remote ref advertisement against during verification.
            var localTagRef: OpaquePointer?
            defer { if let localTagRef { git_reference_free(localTagRef) } }
            try git2Check(
                git_reference_lookup(&localTagRef, repo, "refs/tags/\(name)"),
                context: "Lookup local tag \(name)"
            )
            guard let localTagOidPtr = git_reference_target(localTagRef) else {
                throw LocalGitError.pushFailed(String(localized: "Could not resolve local tag \(name) for verification."))
            }
            var localTagOid = localTagOidPtr.pointee

            var pushRemote: OpaquePointer?
            defer { if let pushRemote { git_remote_free(pushRemote) } }
            let remoteCode = git_remote_lookup(&pushRemote, repo, "origin")
            if remoteCode != 0 {
                throw LocalGitError.pushFailed(String(localized: "No remote 'origin' configured."))
            }

            var pushOpts = git_push_options()
            git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))

            let remoteURL = Self.pushURL(of: pushRemote)
            let ctx = PushContext(credentials: GitRemoteCredentials.fromTransportPayload(pat), remoteURL: remoteURL)
            let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
            defer { Unmanaged<PushContext>.fromOpaque(ctxPtr).release() }

            pushOpts.callbacks.credentials = pushCredentialCallback
            pushOpts.callbacks.certificate_check = certificateCheckCallback
            pushOpts.callbacks.push_update_reference = pushUpdateReferenceCallback
            pushOpts.callbacks.payload = ctxPtr
            pushOpts.follow_redirects = ctx.redirectPolicy

            // refs/tags/<name>:refs/tags/<name>
            let refspec = "refs/tags/\(name):refs/tags/\(name)"
            let refspecCStr = strdup(refspec)!
            defer { free(refspecCStr) }
            let stringsPtr = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
            defer { stringsPtr.deallocate() }
            stringsPtr[0] = refspecCStr
            var refspecs = git_strarray(strings: stringsPtr, count: 1)

            try git2TransportCheck(
                git_remote_push(pushRemote, &refspecs, &pushOpts),
                context: "Push tag \(name)",
                fallback: ctx.callbackErrorMessage,
                credentialContext: ctx,
                wrapping: LocalGitError.pushFailed
            )

            if !ctx.rejectedRefs.isEmpty {
                let detail = ctx.rejectedRefs
                    .map { "\($0.refname): \($0.reason)" }
                    .joined(separator: "; ")
                throw LocalGitError.pushFailed(detail)
            }

            // Same silent-success path as commitAndPush: git_remote_push can
            // return 0 with no rejected refs even when nothing landed on the
            // server. Tags don't have a remote-tracking namespace, so we
            // reconnect (fetch direction) and read the live ref advertisement
            // from origin to confirm the tag is actually there. The credential
            // one-shot guard from the push has to be reset before reconnecting,
            // otherwise pushCredentialCallback will refuse to authenticate.
            ctx.resetAttempts()
            ctx.remoteURL = git_remote_url(pushRemote).map { String(cString: $0) }
            git_remote_disconnect(pushRemote)
            var verifyOpts = git_remote_connect_options()
            git_remote_connect_options_init(&verifyOpts, UInt32(GIT_REMOTE_CONNECT_OPTIONS_VERSION))
            verifyOpts.callbacks = pushOpts.callbacks
            verifyOpts.follow_redirects = ctx.redirectPolicy
            try git2TransportCheck(
                git_remote_connect_ext(pushRemote, GIT_DIRECTION_FETCH, &verifyOpts),
                context: "Reconnect to verify tag \(name)",
                fallback: ctx.callbackErrorMessage,
                credentialContext: ctx,
                wrapping: LocalGitError.pushFailed
            )
            defer { git_remote_disconnect(pushRemote) }

            var remoteHeads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
            var headCount: Int = 0
            try git2Check(
                git_remote_ls(&remoteHeads, &headCount, pushRemote),
                context: "List remote refs to verify tag \(name)"
            )

            let targetName = "refs/tags/\(name)"
            var matched = false
            for i in 0..<headCount {
                guard let headPtr = remoteHeads?[i],
                      let namePtr = headPtr.pointee.name else { continue }
                if String(cString: namePtr) == targetName {
                    var advertisedOid = headPtr.pointee.oid
                    if git_oid_equal(&advertisedOid, &localTagOid) == 0 {
                        let remoteHex = oidToHex(&advertisedOid)
                        let localHex = oidToHex(&localTagOid)
                        throw LocalGitError.pushFailed(
                            "Push reported success but origin has tag \(name) at \(remoteHex.prefix(7)), expected \(localHex.prefix(7))."
                        )
                    }
                    matched = true
                    break
                }
            }
            if !matched {
                throw LocalGitError.pushFailed(
                    "Push reported success but origin does not advertise tag \(name). Check PAT scope and that origin URL points at the right repository."
                )
            }
        }.value
    }

    // MARK: - Commit & Push

    func commitAndPush(
        message: String,
        authorName: String,
        authorEmail: String,
        pat: String,
        expectedBranch: String? = nil,
        safetyExpectation: PushSafetyExpectation? = nil
    ) async throws -> LocalPushResult {
        let path = self.localURL.path
        let cancellationSignal = LocalGitCancellationSignal()

        let operation = Task.detached {
            try cancellationSignal.checkCancellation()
            // Open repository
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            try Self.ensurePushServerAllowed(repo: repo, pat: pat)

            // Use currently staged content only.
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            if expectedBranch != nil {
                try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
            }
            // Never record pre-pull file versions over HEAD: that silently
            // reverts the incoming changes on the remote (issue #130).
            if let pending = try? PendingCheckoutInspector.inspect(repo: repo), !pending.staleIndexPaths.isEmpty {
                throw LocalGitError.pullNotFinished(paths: pending.staleIndexPaths)
            }
            let baselineIndexChecksum = try Self.indexChecksumHex(index)

            let stagedPaths = try Self.stagedChangePaths(repo: repo, index: index)
            guard !stagedPaths.isEmpty else {
                throw LocalGitError.noChanges
            }

            try GitLFSService.validateNoLargeNonLFSBlobs(repo: repo, index: index, candidatePaths: stagedPaths)

            try await GitLFSService(
                localURL: URL(fileURLWithPath: path, isDirectory: true),
                credentials: GitRemoteCredentials.fromTransportPayload(pat)
            ).verifyPushAllowed(changedPaths: stagedPaths)

            try cancellationSignal.checkCancellation()
            // One journal section for the index lock and the ref locks below,
            // declared first so it ends after all of them are released.
            // `recover: false`: the index was read to build the commit. A
            // stale lock in the way is recovered by the busy-lock retry.
            let commitLockJournal = GitOwnLockJournal.Section(gitDir: gitRepositoryDirectory(repo), recover: false)
            defer { commitLockJournal.end() }
            let commitIndexLock = try Self.lockUnchangedIndex(
                repo: repo,
                index: index,
                baselineChecksum: baselineIndexChecksum,
                journal: commitLockJournal
            )
            defer { commitIndexLock.release() }
            if expectedBranch != nil {
                try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
            }

            // Write the staged index tree
            var treeOid = git_oid()
            try git2Check(git_index_write_tree(&treeOid, index), context: "Write tree from staged index")

            var tree: OpaquePointer?
            defer { if let tree { git_tree_free(tree) } }
            try git2Check(git_tree_lookup(&tree, repo, &treeOid), context: "Lookup tree")

            // Resolve optional HEAD commit (parent for non-initial commit)
            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }

            var parentCommit: OpaquePointer?
            defer { if let parentCommit { git_commit_free(parentCommit) } }
            var expectedParentOID: git_oid?

            let headCode = git_repository_head(&headRef, repo)
            if headCode == 0 {
                guard let headOid = git_reference_target(headRef) else {
                    throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for commit"))
                }
                let headOidCopy = headOid.pointee
                expectedParentOID = headOidCopy
                var lookupOID = headOidCopy
                try git2Check(
                    git_commit_lookup(&parentCommit, repo, &lookupOID),
                    context: "Lookup HEAD commit"
                )
            } else if headCode != GIT_EUNBORNBRANCH.rawValue && headCode != GIT_ENOTFOUND.rawValue {
                try git2Check(headCode, context: "Read HEAD")
            }

            let localRefName: String
            let branchName: String
            if headCode == 0, let headRef {
                branchName = git_reference_shorthand(headRef).map { String(cString: $0) } ?? "main"
                localRefName = "refs/heads/\(branchName)"
            } else {
                var symbolicHead: OpaquePointer?
                defer { if let symbolicHead { git_reference_free(symbolicHead) } }
                try git2Check(git_reference_lookup(&symbolicHead, repo, "HEAD"), context: "Read unborn HEAD")
                guard let target = git_reference_symbolic_target(symbolicHead) else {
                    throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for commit"))
                }
                localRefName = String(cString: target)
                branchName = localRefName.replacingOccurrences(of: "refs/heads/", with: "")
            }
            if let expectedBranch, branchName != expectedBranch {
                throw LocalGitError.wrongBranch(expected: expectedBranch, actual: branchName)
            }
            if let safetyExpectation, safetyExpectation.branch != branchName {
                throw LocalGitError.wrongBranch(expected: safetyExpectation.branch, actual: branchName)
            }
            if let safetyExpectation {
                var plannedLocalOID = try Self.oid(
                    hex: safetyExpectation.localCommitSHA,
                    context: "Read expected commit parent"
                )
                guard var parentOID = expectedParentOID,
                      git_oid_equal(&parentOID, &plannedLocalOID) != 0 else {
                    throw LocalGitError.commitFailed(
                        String(localized: "The local branch changed before commit. Publication was stopped.")
                    )
                }
            }

            // Create author/committer signature.
            var sig: UnsafeMutablePointer<git_signature>?
            defer { if let sig { git_signature_free(sig) } }
            try createGitSignature(&sig, authorName: authorName, authorEmail: authorEmail)

            // First create an immutable commit object without updating HEAD.
            // Then lock symbolic HEAD and its branch, compare the exact old OID,
            // and publish the new target transactionally. A same-named branch
            // advance can therefore never be replaced by automation.
            try cancellationSignal.checkCancellation()
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            var commitOid = git_oid()
            if let parentCommit {
                var parents: [OpaquePointer?] = [parentCommit]
                try parents.withUnsafeMutableBufferPointer { buf in
                    try git2Check(
                        git_commit_create(
                            &commitOid, repo, nil,
                            sig, sig,
                            nil,
                            message,
                            tree,
                            1,
                            buf.baseAddress
                        ),
                        context: "Create commit object"
                    )
                }
            } else {
                try git2Check(
                    git_commit_create(
                        &commitOid, repo, nil,
                        sig, sig,
                        nil,
                        message,
                        tree,
                        0,
                        nil
                    ),
                    context: "Create initial commit object"
                )
            }

            self.commitBeforeRefTransaction?()
            var commitTransaction: OpaquePointer?
            defer { if let commitTransaction { git_transaction_free(commitTransaction) } }
            try await lockRefsInNewTransaction(
                &commitTransaction, repo: repo, refNames: ["HEAD", localRefName],
                context: "Create commit ref transaction", journal: commitLockJournal,
                deadline: ProcessInfo.processInfo.systemUptime + gitRefLockWaitTimeout,
                cancellationSignal: cancellationSignal
            )

            var lockedHEAD: OpaquePointer?
            defer { if let lockedHEAD { git_reference_free(lockedHEAD) } }
            try git2Check(git_reference_lookup(&lockedHEAD, repo, "HEAD"), context: "Re-read locked HEAD")
            guard let lockedTarget = git_reference_symbolic_target(lockedHEAD),
                  String(cString: lockedTarget) == localRefName else {
                throw LocalGitError.wrongBranch(expected: branchName, actual: "HEAD")
            }

            var lockedBranch: OpaquePointer?
            defer { if let lockedBranch { git_reference_free(lockedBranch) } }
            let lockedBranchCode = git_reference_lookup(&lockedBranch, repo, localRefName)
            if var expectedParentOID {
                try git2Check(lockedBranchCode, context: "Re-read locked branch")
                guard let lockedOID = git_reference_target(lockedBranch),
                      git_oid_equal(lockedOID, &expectedParentOID) != 0 else {
                    throw LocalGitError.commitFailed(
                        String(localized: "The local branch changed before commit. Publication was stopped.")
                    )
                }
            } else if lockedBranchCode != GIT_ENOTFOUND.rawValue {
                if lockedBranchCode == 0 {
                    throw LocalGitError.commitFailed(
                        String(localized: "The local branch changed before commit. Publication was stopped.")
                    )
                }
                try git2Check(lockedBranchCode, context: "Re-read unborn branch")
            }

            try git2Check(
                git_transaction_set_target(commitTransaction, localRefName, &commitOid, sig, "commit: \(message)"),
                context: "Queue commit branch update"
            )
            try git2Check(git_transaction_commit(commitTransaction), context: "Commit branch update")
            commitLockJournal.end()

            let commitSHA = oidToHex(&commitOid)
            GitTransferProgressCenter.shared.report(path: path, .committed(files: stagedPaths.count, sha: commitSHA))
            do {
            commitIndexLock.release()
            try cancellationSignal.checkCancellation()

            var lfsPointerPaths = stagedPaths
            var pushHeadRef: OpaquePointer?
            if git_repository_head(&pushHeadRef, repo) == 0, let pushHeadRef {
                defer { git_reference_free(pushHeadRef) }
                let pushedPaths = try Self.pushedChangePaths(repo: repo, headRef: pushHeadRef)
                if !pushedPaths.isEmpty {
                    lfsPointerPaths = pushedPaths
                }
            }

            let lfsPointers = try GitLFSService.pointersInIndex(
                repo: repo,
                index: index,
                candidatePaths: lfsPointerPaths
            )
            if !lfsPointers.isEmpty {
                GitTransferProgressCenter.shared.report(path: path, .lfsUploadStarted(
                    count: lfsPointers.count,
                    bytes: lfsPointers.reduce(Int64(0)) { $0 + $1.size }
                ))
                let uploaded = try await GitLFSService(
                    localURL: URL(fileURLWithPath: path, isDirectory: true),
                    credentials: GitRemoteCredentials.fromTransportPayload(pat)
                ).uploadObjects(lfsPointers)
                GitTransferProgressCenter.shared.report(path: path, .lfsUploadFinished)
                await DebugLogger.shared.info("lfs", "Uploaded Git LFS objects before push", detail: "\(uploaded) uploaded, \(lfsPointers.count) referenced")
            }
            try cancellationSignal.checkCancellation()
            do {
                let prePushIndexLock = try Self.lockUnchangedIndex(
                    repo: repo,
                    index: index,
                    baselineChecksum: baselineIndexChecksum
                )
                defer { prePushIndexLock.release() }
                if expectedBranch != nil {
                    try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
                }
                try Self.ensureCurrentBranch(repo: repo, expected: branchName, target: &commitOid)
            }

            // The deterministic race hook is before the final branch and origin
            // snapshots. Production then pushes the exact OID observed below;
            // negotiation rejects a deleted/advanced destination branch.
            self.pushBeforeTransport?()
            try cancellationSignal.checkCancellation()
            do {
                let transportIndexLock = try Self.lockUnchangedIndex(
                    repo: repo,
                    index: index,
                    baselineChecksum: baselineIndexChecksum
                )
                defer { transportIndexLock.release() }
                if expectedBranch != nil {
                    try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
                }
                try Self.ensureCurrentBranch(repo: repo, expected: branchName, target: &commitOid)
            }

            var pushRemote: OpaquePointer?
            defer {
                cancellationSignal.unregister(remote: pushRemote)
                if let pushRemote { git_remote_free(pushRemote) }
            }
            let remoteCode = git_remote_lookup(&pushRemote, repo, "origin")
            if remoteCode != 0 {
                throw LocalGitError.pushFailed(String(localized: "No remote 'origin' configured."))
            }
            try Self.ensureRemoteIdentity(pushRemote, matches: safetyExpectation)
            cancellationSignal.register(remote: pushRemote)
            try cancellationSignal.checkCancellation()

            var pushOpts = git_push_options()
            git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))

            let remoteURL = Self.pushURL(of: pushRemote)
            let pushCtx = PushContext(
                credentials: GitRemoteCredentials.fromTransportPayload(pat),
                remoteURL: remoteURL,
                cancellationSignal: cancellationSignal
            )
            pushCtx.progressPath = path
            let destinationRef = "refs/heads/\(branchName)"
            pushCtx.expectedDestinationRef = destinationRef
            pushCtx.expectedLocalOID = commitOid
            if let safetyExpectation {
                pushCtx.expectedRemoteOID = try Self.oid(
                    hex: safetyExpectation.remoteCommitSHA,
                    context: "Read expected remote branch target"
                )
            }
            let pushCtxPtr = Unmanaged.passRetained(pushCtx).toOpaque()
            defer { Unmanaged<PushContext>.fromOpaque(pushCtxPtr).release() }

            pushOpts.callbacks.credentials = pushCredentialCallback
            pushOpts.callbacks.certificate_check = certificateCheckCallback
            pushOpts.callbacks.push_transfer_progress = pushTransferProgressCallback
            pushOpts.callbacks.push_negotiation = pushNegotiationCallback
            pushOpts.callbacks.push_update_reference = pushUpdateReferenceCallback
            pushOpts.callbacks.payload = pushCtxPtr
            pushOpts.follow_redirects = pushCtx.redirectPolicy

            let refspec = "\(destinationRef):\(destinationRef)"
            let refspecCStr = strdup(refspec)!
            defer { free(refspecCStr) }
            let refStringsPtr = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
            defer { refStringsPtr.deallocate() }
            refStringsPtr[0] = refspecCStr
            var refspecs = git_strarray(strings: refStringsPtr, count: 1)

            let pushCode = git_remote_push(pushRemote, &refspecs, &pushOpts)

            if !pushCtx.rejectedRefs.isEmpty {
                let detail = pushCtx.rejectedRefs
                    .map { "\($0.refname): \($0.reason)" }
                    .joined(separator: "; ")
                throw LocalGitError.pushFailed(detail)
            }
            let destinationAccepted = pushCtx.acceptedRefs.contains(destinationRef)
            if !destinationAccepted {
                if pushCode < 0 {
                    try git2TransportCheck(
                        pushCode,
                        context: "Push to origin",
                        fallback: pushCtx.callbackErrorMessage,
                        credentialContext: pushCtx,
                        wrapping: LocalGitError.pushFailed
                    )
                }
                throw LocalGitError.pushFailed(
                    String(localized: "Origin did not confirm that the branch was published. Publication status is unknown.")
                )
            }
            guard pushCtx.negotiationValidated else {
                throw LocalGitError.pushFailed(
                    String(localized: "Origin did not confirm the expected branch update. Publication status is unknown.")
                )
            }

            // An exact nil-status update callback is authoritative even if the
            // surrounding transport later reports cancellation or disconnect.
            self.pushAccepted?()

            // Exact per-ref acceptance is authoritative publication success.
            return LocalPushResult(commitSHA: commitSHA)
            } catch {
                if error.isCancellation { throw error }
                let trustError: GitLFSSSHHostKeyTrustError?
                if case LocalGitError.sshHostKeyTrustRequired(let value) = error {
                    trustError = value
                } else {
                    trustError = nil
                }
                throw LocalCommitSavedNotPushedError(
                    commitSHA: commitSHA,
                    message: error.localizedDescription,
                    trustError: trustError
                )
            }
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            cancellationSignal.cancel()
            operation.cancel()
        }
    }

    // MARK: - Push Current Branch (post-merge push without committing)

    func pushCurrentBranch(
        pat: String,
        expectedBranch: String? = nil,
        safetyExpectation: PushSafetyExpectation? = nil
    ) async throws {
        try await pushBranch(pat: pat, expectedBranch: expectedBranch, safetyExpectation: safetyExpectation, processLFS: true)
    }

    /// The caller must validate the immutable reviewed commit tree as regular,
    /// bounded, non-LFS content before using this first-publication transport.
    /// Its mutable index must never select extra LFS objects for upload.
    func pushReviewedNonLFSBranch(pat: String, safetyExpectation: PushSafetyExpectation) async throws {
        try await pushBranch(
            pat: pat, expectedBranch: safetyExpectation.branch,
            safetyExpectation: safetyExpectation, processLFS: false
        )
    }

    private func pushBranch(
        pat: String, expectedBranch: String?, safetyExpectation: PushSafetyExpectation?, processLFS: Bool
    ) async throws {
        let path = self.localURL.path
        let cancellationSignal = LocalGitCancellationSignal()

        let operation = Task.detached {
            try cancellationSignal.checkCancellation()
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            try Self.ensurePushServerAllowed(repo: repo, pat: pat)

            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            try git2Check(git_repository_head(&headRef, repo), context: "Read HEAD")

            guard let headTarget = git_reference_target(headRef) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for push"))
            }
            var expectedLocalOID = headTarget.pointee

            let branchName = git_reference_shorthand(headRef).map { String(cString: $0) } ?? "main"
            if let expectedBranch, branchName != expectedBranch {
                throw LocalGitError.wrongBranch(expected: expectedBranch, actual: branchName)
            }
            if let safetyExpectation, safetyExpectation.branch != branchName {
                throw LocalGitError.wrongBranch(expected: safetyExpectation.branch, actual: branchName)
            }
            if let safetyExpectation {
                // Do not adopt a HEAD advanced by another Git client after the
                // runner's plan. Retain this OID through transport negotiation.
                expectedLocalOID = try Self.oid(
                    hex: safetyExpectation.localCommitSHA,
                    context: "Read expected local branch target"
                )
                try Self.ensureCurrentBranch(repo: repo, expected: branchName, target: &expectedLocalOID)
            }

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Open index before push")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            let baselineIndexChecksum = try Self.indexChecksumHex(index)
            if processLFS {
                let pushedPaths = try Self.pushedChangePaths(repo: repo, headRef: headRef)
                try GitLFSService.validateNoLargeNonLFSBlobs(
                    repo: repo,
                    index: index,
                    candidatePaths: pushedPaths.isEmpty ? nil : pushedPaths
                )
                try await GitLFSService(
                    localURL: URL(fileURLWithPath: path, isDirectory: true),
                    credentials: GitRemoteCredentials.fromTransportPayload(pat)
                ).verifyPushAllowed(changedPaths: pushedPaths, refName: "refs/heads/\(branchName)")
                try cancellationSignal.checkCancellation()
                let lfsPointers = pushedPaths.isEmpty ? [] : try GitLFSService.pointersInIndex(
                    repo: repo, index: index, candidatePaths: pushedPaths
                )
                if !lfsPointers.isEmpty {
                    GitTransferProgressCenter.shared.report(path: path, .lfsUploadStarted(
                        count: lfsPointers.count,
                        bytes: lfsPointers.reduce(Int64(0)) { $0 + $1.size }
                    ))
                    let uploaded = try await GitLFSService(
                        localURL: URL(fileURLWithPath: path, isDirectory: true),
                        credentials: GitRemoteCredentials.fromTransportPayload(pat)
                    ).uploadObjects(lfsPointers)
                    GitTransferProgressCenter.shared.report(path: path, .lfsUploadFinished)
                    await DebugLogger.shared.info("lfs", "Uploaded Git LFS objects before branch push", detail: "\(uploaded) uploaded, \(lfsPointers.count) referenced")
                }
            }
            try cancellationSignal.checkCancellation()
            do {
                let prePushIndexLock = try Self.lockUnchangedIndex(
                    repo: repo,
                    index: index,
                    baselineChecksum: baselineIndexChecksum
                )
                defer { prePushIndexLock.release() }
                if expectedBranch != nil {
                    try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
                }
                try Self.ensureCurrentBranch(repo: repo, expected: branchName, target: &expectedLocalOID)
            }

            self.pushBeforeTransport?()
            try cancellationSignal.checkCancellation()
            do {
                let transportIndexLock = try Self.lockUnchangedIndex(
                    repo: repo,
                    index: index,
                    baselineChecksum: baselineIndexChecksum
                )
                defer { transportIndexLock.release() }
                if expectedBranch != nil {
                    try Self.ensureNoUnstagedWorktreeChanges(repo: repo)
                }
                try Self.ensureCurrentBranch(repo: repo, expected: branchName, target: &expectedLocalOID)
            }

            var pushRemote: OpaquePointer?
            defer {
                cancellationSignal.unregister(remote: pushRemote)
                if let pushRemote { git_remote_free(pushRemote) }
            }
            let remoteCode = git_remote_lookup(&pushRemote, repo, "origin")
            if remoteCode != 0 {
                throw LocalGitError.pushFailed(String(localized: "No remote 'origin' configured."))
            }
            try Self.ensureRemoteIdentity(pushRemote, matches: safetyExpectation)
            cancellationSignal.register(remote: pushRemote)
            try cancellationSignal.checkCancellation()

            var pushOpts = git_push_options()
            git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))

            let remoteURL = Self.pushURL(of: pushRemote)
            let pushCtx = PushContext(
                credentials: GitRemoteCredentials.fromTransportPayload(pat),
                remoteURL: remoteURL,
                cancellationSignal: cancellationSignal
            )
            pushCtx.progressPath = path
            let destinationRef = "refs/heads/\(branchName)"
            pushCtx.expectedDestinationRef = destinationRef
            pushCtx.expectedLocalOID = expectedLocalOID
            if let safetyExpectation {
                pushCtx.expectedRemoteOID = try Self.oid(
                    hex: safetyExpectation.remoteCommitSHA,
                    context: "Read expected remote branch target"
                )
            }
            let pushCtxPtr = Unmanaged.passRetained(pushCtx).toOpaque()
            defer { Unmanaged<PushContext>.fromOpaque(pushCtxPtr).release() }

            pushOpts.callbacks.credentials = pushCredentialCallback
            pushOpts.callbacks.certificate_check = certificateCheckCallback
            pushOpts.callbacks.push_transfer_progress = pushTransferProgressCallback
            pushOpts.callbacks.push_negotiation = pushNegotiationCallback
            pushOpts.callbacks.push_update_reference = pushUpdateReferenceCallback
            pushOpts.callbacks.payload = pushCtxPtr
            pushOpts.follow_redirects = pushCtx.redirectPolicy

            let refspec = "\(destinationRef):\(destinationRef)"
            let refspecCStr = strdup(refspec)!
            defer { free(refspecCStr) }
            let refStringsPtr = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
            defer { refStringsPtr.deallocate() }
            refStringsPtr[0] = refspecCStr
            var refspecs = git_strarray(strings: refStringsPtr, count: 1)

            let pushCode = git_remote_push(pushRemote, &refspecs, &pushOpts)

            if !pushCtx.rejectedRefs.isEmpty {
                let detail = pushCtx.rejectedRefs
                    .map { "\($0.refname): \($0.reason)" }
                    .joined(separator: "; ")
                throw LocalGitError.pushFailed(detail)
            }
            let destinationAccepted = pushCtx.acceptedRefs.contains(destinationRef)
            if !destinationAccepted {
                if pushCode < 0 {
                    try git2TransportCheck(
                        pushCode,
                        context: "Push to origin",
                        fallback: pushCtx.callbackErrorMessage,
                        credentialContext: pushCtx,
                        wrapping: LocalGitError.pushFailed
                    )
                }
                throw LocalGitError.pushFailed(
                    String(localized: "Origin did not confirm that the branch was published. Publication status is unknown.")
                )
            }
            guard pushCtx.negotiationValidated else {
                throw LocalGitError.pushFailed(
                    String(localized: "Origin did not confirm the expected branch update. Publication status is unknown.")
                )
            }

            self.pushAccepted?()
        }
        try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            cancellationSignal.cancel()
            operation.cancel()
        }
    }

    // MARK: - History

    func commitHistory(limit: Int, skip: Int) async throws -> [GitCommitSummary] {
        let repoPath = self.localURL.path
        let safeLimit = max(0, limit)
        let safeSkip = max(0, skip)

        return try await Task.detached {
            guard safeLimit > 0 else { return [] }

            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var walk: OpaquePointer?
            defer { if let walk { git_revwalk_free(walk) } }
            try git2Check(git_revwalk_new(&walk, repo), context: "Create revwalk")

            let sortMode = UInt32(GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue)
            git_revwalk_sorting(walk, sortMode)

            let pushHeadCode = git_revwalk_push_head(walk)
            if pushHeadCode == GIT_EUNBORNBRANCH.rawValue || pushHeadCode == GIT_ENOTFOUND.rawValue {
                return []
            }
            try git2Check(pushHeadCode, context: "Push HEAD to revwalk")

            var summaries: [GitCommitSummary] = []
            summaries.reserveCapacity(safeLimit)

            var oid = git_oid()
            var walked = 0

            while summaries.count < safeLimit {
                let nextCode = git_revwalk_next(&oid, walk)
                if nextCode == GIT_ITEROVER.rawValue {
                    break
                }
                try git2Check(nextCode, context: "Read next commit from history")

                if walked < safeSkip {
                    walked += 1
                    continue
                }

                var commit: OpaquePointer?
                defer { if let commit { git_commit_free(commit) } }
                var oidCopy = oid
                try git2Check(git_commit_lookup(&commit, repo, &oidCopy), context: "Lookup history commit")

                let fullMessage = git_commit_message(commit).map { String(cString: $0) } ?? ""
                let summaryMessage = fullMessage.components(separatedBy: .newlines).first ?? fullMessage
                let author = git_commit_author(commit)

                let authorName = author?.pointee.name.map { String(cString: $0) } ?? ""
                let authorEmail = author?.pointee.email.map { String(cString: $0) } ?? ""
                let authoredDate = Self.dateFromSignature(author)
                let oidHex = oidToHex(&oidCopy)

                summaries.append(
                    GitCommitSummary(
                        oid: oidHex,
                        shortOID: String(oidHex.prefix(7)),
                        message: summaryMessage,
                        authorName: authorName,
                        authorEmail: authorEmail,
                        authoredDate: authoredDate
                    )
                )

                walked += 1
            }

            return summaries
        }.value
    }

    func commitDetail(oid: String) async throws -> GitCommitDetail {
        let repoPath = self.localURL.path
        let trimmedOID = oid.trimmingCharacters(in: .whitespacesAndNewlines)

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var targetOID = git_oid()
            try trimmedOID.withCString { cOID in
                try git2Check(git_oid_fromstr(&targetOID, cOID), context: "Parse commit OID")
            }

            var commit: OpaquePointer?
            defer { if let commit { git_commit_free(commit) } }
            try git2Check(git_commit_lookup(&commit, repo, &targetOID), context: "Lookup commit detail")

            let message = git_commit_message(commit).map { String(cString: $0) } ?? ""

            let authorSig = git_commit_author(commit)
            let authorName = authorSig?.pointee.name.map { String(cString: $0) } ?? ""
            let authorEmail = authorSig?.pointee.email.map { String(cString: $0) } ?? ""
            let authoredDate = Self.dateFromSignature(authorSig)

            let committerSig = git_commit_committer(commit)
            let committerName = committerSig?.pointee.name.map { String(cString: $0) } ?? ""
            let committerEmail = committerSig?.pointee.email.map { String(cString: $0) } ?? ""
            let committedDate = Self.dateFromSignature(committerSig)

            let parentCount = Int(git_commit_parentcount(commit))
            let parentOIDs: [String] = (0..<parentCount).compactMap { idx in
                guard let parentOID = git_commit_parent_id(commit, UInt32(idx)) else { return nil }
                return oidToHex(parentOID)
            }

            var commitTree: OpaquePointer?
            defer { if let commitTree { git_tree_free(commitTree) } }
            try git2Check(git_commit_tree(&commitTree, commit), context: "Read commit tree")

            var parentCommit: OpaquePointer?
            defer { if let parentCommit { git_commit_free(parentCommit) } }
            var parentTree: OpaquePointer?
            defer { if let parentTree { git_tree_free(parentTree) } }

            if let firstParentOID = git_commit_parent_id(commit, 0) {
                var parentOIDCopy = firstParentOID.pointee
                try git2Check(git_commit_lookup(&parentCommit, repo, &parentOIDCopy), context: "Lookup parent commit")
                try git2Check(git_commit_tree(&parentTree, parentCommit), context: "Read parent tree")
            }

            var diffOptions = git_diff_options()
            git_diff_options_init(&diffOptions, UInt32(GIT_DIFF_OPTIONS_VERSION))

            var diff: OpaquePointer?
            defer { if let diff { git_diff_free(diff) } }
            try git2Check(
                git_diff_tree_to_tree(&diff, repo, parentTree, commitTree, &diffOptions),
                context: "Build commit detail diff"
            )

            var changedFiles: [GitCommitFileChange] = []
            if let diff {
                let deltaCount = Int(git_diff_num_deltas(diff))
                changedFiles.reserveCapacity(deltaCount)

                for i in 0..<deltaCount {
                    guard let delta = git_diff_get_delta(diff, i)?.pointee else { continue }
                    let oldPath = delta.old_file.path.map { String(cString: $0) }
                    let newPath = delta.new_file.path.map { String(cString: $0) }
                    let path = newPath ?? oldPath ?? "<unknown>"

                    changedFiles.append(
                        GitCommitFileChange(
                            path: path,
                            oldPath: oldPath,
                            newPath: newPath,
                            changeType: Self.diffChangeType(from: delta.status)
                        )
                    )
                }
            }

            let oidHex = oidToHex(&targetOID)
            return GitCommitDetail(
                oid: oidHex,
                message: message,
                authorName: authorName,
                authorEmail: authorEmail,
                authoredDate: authoredDate,
                committerName: committerName,
                committerEmail: committerEmail,
                committedDate: committedDate,
                parentOIDs: parentOIDs,
                changedFiles: changedFiles
            )
        }.value
    }

    // MARK: - Repository Info & Status

    func repoInfo() async throws -> LocalRepoInfo {
        let path = self.localURL.path

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")

            // Normalize filenames for status without changing on-disk metadata.
            // Foreground refresh must not invalidate another workflow's review.
            try git2Check(clibgit2_repository_use_readonly_unicode_config(repo), context: "Configure Unicode status reads")

            // Read HEAD
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")

            let branch: String
            if let name = git_reference_shorthand(head) {
                branch = String(cString: name)
            } else {
                branch = "main"
            }
            let commitSHA = try oidToHex(directTarget(of: head, name: "HEAD"))

            let entries = (try? Self.statusEntries(repo: repo)) ?? []
            let changeCount = entries.count
            let syncState = Self.syncState(repo: repo, head: head)

            return LocalRepoInfo(
                branch: branch,
                commitSHA: commitSHA,
                changeCount: changeCount,
                syncState: syncState,
                statusEntries: entries
            )
        }.value
    }

    // MARK: - Fetch Remote

    func fetchRemote(pat: String) async throws {
        let path = self.localURL.path
        try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            try Self.fetchOrigin(repo: repo, pat: pat)
        }.value
    }

    // MARK: - Helpers

    private static func hydrateLFSIfNeeded(
        localURL: URL,
        pat: String,
        candidatePaths: [String]? = nil,
        beforeReplacement: (@Sendable (String) -> Void)? = nil
    ) async throws -> GitLFSHydrateResult {
        // Record what still needs hydrating before any download starts. A run
        // that is cancelled (background time running out) or fails leaves the
        // record behind, and the next pull finishes the job even when HEAD is
        // already current (issue #353).
        let pending = GitLFSPendingHydration.merge(candidatePaths, into: localURL)
        PullBreadcrumbs.stage("LFS", repositoryPath: localURL.path)
        defer { PullBreadcrumbs.end(repositoryPath: localURL.path) }
        let result = try await GitLFSService(
            localURL: localURL,
            credentials: GitRemoteCredentials.fromTransportPayload(pat),
            beforeReplacement: beforeReplacement
        ).hydrateWorktree(candidatePaths: pending.paths)
        GitLFSPendingHydration.clear(pending, in: localURL)
        return result
    }

    /// Finishes LFS hydration that an earlier clone or pull left unfinished,
    /// or returns nil when nothing is pending.
    private static func resumePendingLFSHydration(localURL: URL, pat: String) async throws -> GitLFSHydrateResult? {
        guard GitLFSPendingHydration.load(from: localURL) != nil else { return nil }
        return try await hydrateLFSIfNeeded(localURL: localURL, pat: pat, candidatePaths: [])
    }

    /// Runs pending hydration for a pull whose plan found nothing new to
    /// fetch. Failures become attention on an unmoved HEAD rather than errors.
    private func resumePendingLFSHydrationForUpToDatePull(commitSHA: String, pat: String) async -> LocalPullResult? {
        do {
            guard let result = try await Self.resumePendingLFSHydration(localURL: localURL, pat: pat) else { return nil }
            if result.checkedOutCount > 0 {
                await DebugLogger.shared.info("lfs", "Finished interrupted Git LFS hydration", detail: "\(result.checkedOutCount) files")
            }
            return LocalPullResult(updated: result.checkedOutCount > 0, newCommitSHA: commitSHA)
        } catch is CancellationError {
            return LocalPullResult(updated: false, newCommitSHA: commitSHA, attention: .cancelledAfterUpdate)
        } catch LocalGitError.lfsHydrationBlockedByLocalChanges(let path) {
            return LocalPullResult(updated: false, newCommitSHA: commitSHA, attention: .lfsHydrationBlockedByLocalChanges(path: path))
        } catch LocalGitError.sshHostKeyTrustRequired(let error) {
            return LocalPullResult(updated: false, newCommitSHA: commitSHA, attention: .lfsAuthenticationOrTrustRequired(message: error.localizedDescription))
        } catch {
            return LocalPullResult(updated: false, newCommitSHA: commitSHA, attention: .lfsHydrationFailed(message: error.localizedDescription))
        }
    }

    /// Re-runs Git LFS hydration for the whole worktree. Used to retry after
    /// the user trusts an SSH host key that blocked hydration during a clone
    /// that otherwise completed.
    func hydrateLFSObjects(pat: String) async throws -> GitLFSHydrateResult {
        try await Self.hydrateLFSIfNeeded(localURL: localURL, pat: pat)
    }

    static func classifyPullAction(ahead: Int, behind: Int, hasLocalChanges: Bool) -> PullPlanAction {
        if ahead > 0 && behind > 0 {
            return .diverged
        }
        if behind > 0 {
            return hasLocalChanges ? .blockedByLocalChanges : .fastForward
        }
        // Local ahead-only, unrelated graph, or identical refs.
        return .upToDate
    }

    private static func isRebaseState(_ state: Int32) -> Bool {
        state == Int32(GIT_REPOSITORY_STATE_REBASE.rawValue)
            || state == Int32(GIT_REPOSITORY_STATE_REBASE_INTERACTIVE.rawValue)
            || state == Int32(GIT_REPOSITORY_STATE_REBASE_MERGE.rawValue)
    }

    private static func advanceRebase(
        repo: OpaquePointer?,
        rebase: OpaquePointer?,
        signature: UnsafeMutablePointer<git_signature>?
    ) throws {
        while true {
            var operation: UnsafeMutablePointer<git_rebase_operation>?
            let nextCode = git_rebase_next(&operation, rebase)

            if nextCode == GIT_ITEROVER.rawValue {
                try git2Check(git_rebase_finish(rebase, signature), context: "Finish rebase")
                return
            }

            if nextCode == GIT_EMERGECONFLICT.rawValue || nextCode == GIT_EUNMERGED.rawValue {
                throw LocalGitError.rebaseConflictsDetected
            }

            try git2Check(nextCode, context: "Apply next rebase commit")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Read rebase index")
            if git_index_has_conflicts(index) == 1 {
                throw LocalGitError.rebaseConflictsDetected
            }

            var commitOid = git_oid()
            let commitCode = git_rebase_commit(&commitOid, rebase, nil, signature, nil, nil)
            if commitCode == GIT_EAPPLIED.rawValue {
                continue
            }
            if commitCode == GIT_EUNMERGED.rawValue || commitCode == GIT_EMERGECONFLICT.rawValue {
                throw LocalGitError.rebaseConflictsDetected
            }
            try git2Check(commitCode, context: "Commit rebased change")
        }
    }

    private static func readMergeHeadOID(repo: OpaquePointer?) throws -> git_oid {
        guard let repoPath = git_repository_path(repo) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not read repository path"))
        }

        let mergeHeadURL = URL(fileURLWithPath: String(cString: repoPath)).appendingPathComponent("MERGE_HEAD")
        guard let mergeHeadText = try? String(contentsOf: mergeHeadURL, encoding: .utf8) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "MERGE_HEAD is missing"))
        }

        guard let firstLine = mergeHeadText
            .components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else {
            throw LocalGitError.repositoryCorrupted(String(localized: "MERGE_HEAD is empty"))
        }

        let oidString = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        var mergeHeadOid = git_oid()
        try oidString.withCString { cOID in
            try git2Check(git_oid_fromstr(&mergeHeadOid, cOID), context: "Parse MERGE_HEAD")
        }
        return mergeHeadOid
    }

    private static func dateFromSignature(_ signature: UnsafePointer<git_signature>?) -> Date {
        guard let signature else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(signature.pointee.when.time))
    }

    private static func conflictSessionKind(from state: UInt32) -> ConflictSessionKind {
        switch state {
        case GIT_REPOSITORY_STATE_NONE.rawValue:
            return .none
        case GIT_REPOSITORY_STATE_MERGE.rawValue:
            return .merge
        case GIT_REPOSITORY_STATE_REBASE.rawValue,
             GIT_REPOSITORY_STATE_REBASE_INTERACTIVE.rawValue,
             GIT_REPOSITORY_STATE_REBASE_MERGE.rawValue:
            return .rebase
        case GIT_REPOSITORY_STATE_CHERRYPICK.rawValue,
             GIT_REPOSITORY_STATE_CHERRYPICK_SEQUENCE.rawValue:
            return .cherryPick
        case GIT_REPOSITORY_STATE_REVERT.rawValue,
             GIT_REPOSITORY_STATE_REVERT_SEQUENCE.rawValue:
            return .revert
        case GIT_REPOSITORY_STATE_APPLY_MAILBOX.rawValue,
             GIT_REPOSITORY_STATE_APPLY_MAILBOX_OR_REBASE.rawValue:
            return .applyMailbox
        default:
            return .unknown
        }
    }

    private static func splitPatchByFile(_ rawPatch: String) -> [String] {
        guard !rawPatch.isEmpty else { return [] }

        let normalized = rawPatch.hasPrefix("diff --git ")
            ? rawPatch
            : "diff --git \(rawPatch)"

        let parts = normalized.components(separatedBy: "\ndiff --git ")
        return parts.enumerated().compactMap { index, part in
            guard !part.isEmpty else { return nil }
            if index == 0 {
                return part
            }
            return "diff --git \(part)"
        }
    }

    private static func headTreeForDiff(repo: OpaquePointer?) throws -> OpaquePointer? {
        var headRef: OpaquePointer?
        defer { if let headRef { git_reference_free(headRef) } }

        let headCode = git_repository_head(&headRef, repo)
        if headCode == GIT_EUNBORNBRANCH.rawValue || headCode == GIT_ENOTFOUND.rawValue {
            return nil
        }

        try git2Check(headCode, context: "Read HEAD for diff")
        guard let headOid = git_reference_target(headRef) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for diff"))
        }

        var headCommit: OpaquePointer?
        defer { if let headCommit { git_commit_free(headCommit) } }

        var headOidCopy = headOid.pointee
        try git2Check(
            git_commit_lookup(&headCommit, repo, &headOidCopy),
            context: "Lookup HEAD commit for diff"
        )

        var headTree: OpaquePointer?
        try git2Check(
            git_commit_tree(&headTree, headCommit),
            context: "Get HEAD tree for diff"
        )

        return headTree
    }

    private static func diffChangeType(from status: git_delta_t) -> GitDiffChangeType {
        switch status {
        case GIT_DELTA_ADDED:
            return .added
        case GIT_DELTA_UNTRACKED:
            return .added
        case GIT_DELTA_MODIFIED:
            return .modified
        case GIT_DELTA_DELETED:
            return .deleted
        case GIT_DELTA_RENAMED:
            return .renamed
        case GIT_DELTA_COPIED:
            return .copied
        case GIT_DELTA_TYPECHANGE:
            return .typeChanged
        case GIT_DELTA_UNREADABLE:
            return .unreadable
        case GIT_DELTA_CONFLICTED:
            return .conflicted
        default:
            return .unknown
        }
    }

    private static func hasStagedChanges(repo: OpaquePointer?, index: OpaquePointer?) throws -> Bool {
        try !stagedChangePaths(repo: repo, index: index).isEmpty
    }

    private static func stagedChangePaths(repo: OpaquePointer?, index: OpaquePointer?) throws -> [String] {
        var headRef: OpaquePointer?
        defer { if let headRef { git_reference_free(headRef) } }

        let headCode = git_repository_head(&headRef, repo)
        if headCode == GIT_EUNBORNBRANCH.rawValue || headCode == GIT_ENOTFOUND.rawValue {
            return indexPaths(index: index)
        }

        try git2Check(headCode, context: "Read HEAD for staged diff")
        guard let headOid = git_reference_target(headRef) else {
            return indexPaths(index: index)
        }

        var headCommit: OpaquePointer?
        defer { if let headCommit { git_commit_free(headCommit) } }
        var headOidCopy = headOid.pointee
        try git2Check(
            git_commit_lookup(&headCommit, repo, &headOidCopy),
            context: "Lookup HEAD commit"
        )

        var headTree: OpaquePointer?
        defer { if let headTree { git_tree_free(headTree) } }
        try git2Check(git_commit_tree(&headTree, headCommit), context: "Get HEAD tree")

        var diff: OpaquePointer?
        defer { if let diff { git_diff_free(diff) } }
        try git2Check(
            git_diff_tree_to_index(&diff, repo, headTree, index, nil),
            context: "Diff HEAD tree to index"
        )

        return diffPaths(diff)
    }

    private static func pushedChangePaths(repo: OpaquePointer?, headRef: OpaquePointer?) throws -> [String] {
        guard let repo, let headRef, let headOid = git_reference_target(headRef) else { return [] }

        var upstreamRef: OpaquePointer?
        let upstreamCode = git_branch_upstream(&upstreamRef, headRef)
        defer { if let upstreamRef { git_reference_free(upstreamRef) } }
        guard upstreamCode == 0, let upstreamOid = git_reference_target(upstreamRef) else { return [] }

        var upstreamCommit: OpaquePointer?
        defer { if let upstreamCommit { git_commit_free(upstreamCommit) } }
        var upstreamOidCopy = upstreamOid.pointee
        try git2Check(git_commit_lookup(&upstreamCommit, repo, &upstreamOidCopy), context: "Lookup upstream commit")

        var headCommit: OpaquePointer?
        defer { if let headCommit { git_commit_free(headCommit) } }
        var headOidCopy = headOid.pointee
        try git2Check(git_commit_lookup(&headCommit, repo, &headOidCopy), context: "Lookup HEAD commit")

        var upstreamTree: OpaquePointer?
        defer { if let upstreamTree { git_tree_free(upstreamTree) } }
        try git2Check(git_commit_tree(&upstreamTree, upstreamCommit), context: "Get upstream tree")

        var headTree: OpaquePointer?
        defer { if let headTree { git_tree_free(headTree) } }
        try git2Check(git_commit_tree(&headTree, headCommit), context: "Get HEAD tree")

        var diff: OpaquePointer?
        defer { if let diff { git_diff_free(diff) } }
        try git2Check(
            git_diff_tree_to_tree(&diff, repo, upstreamTree, headTree, nil),
            context: "Diff upstream tree to HEAD"
        )

        return diffPaths(diff)
    }

    private static func indexPaths(index: OpaquePointer?) -> [String] {
        let count = git_index_entrycount(index)
        var paths: Set<String> = []
        for i in 0..<count {
            guard let entry = git_index_get_byindex(index, i),
                  let path = entry.pointee.path else { continue }
            paths.insert(String(cString: path).precomposedStringWithCanonicalMapping)
        }
        return paths.sorted()
    }

    private static func diffPaths(_ diff: OpaquePointer?) -> [String] {
        guard let diff else { return [] }
        let deltaCount = Int(git_diff_num_deltas(diff))
        var paths: Set<String> = []
        for i in 0..<deltaCount {
            guard let delta = git_diff_get_delta(diff, i)?.pointee else { continue }
            if let oldPath = delta.old_file.path {
                paths.insert(String(cString: oldPath).precomposedStringWithCanonicalMapping)
            }
            if let newPath = delta.new_file.path {
                paths.insert(String(cString: newPath).precomposedStringWithCanonicalMapping)
            }
        }
        return paths.sorted()
    }

    /// Gives a private checkout index the current size and date of every file
    /// the update leaves alone. A SAFE checkout does nothing to those files
    /// whatever they contain, but reads one in full when these don't match, as
    /// they never do for a downloaded LFS file (issue #520). Changed paths are
    /// left as they are, so checkout still compares their contents.
    ///
    /// Never use this on the repository's own index: it would hide edits.
    static func matchUntouchedFilesForCheckout(
        index: OpaquePointer?,
        root: URL,
        changedPaths: Set<String>
    ) throws {
        for position in 0..<git_index_entrycount(index) {
            guard let entry = git_index_get_byindex(index, position),
                  let path = entry.pointee.path.map({ String(cString: $0) }),
                  !changedPaths.contains(path) else { continue }
            var info = stat()
            guard lstat(root.path + "/" + path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            var updated = entry.pointee
            updated.file_size = UInt32(truncatingIfNeeded: info.st_size)
            updated.mtime.seconds = Int32(truncatingIfNeeded: info.st_mtimespec.tv_sec)
            updated.mtime.nanoseconds = UInt32(info.st_mtimespec.tv_nsec)
            guard updated.file_size != entry.pointee.file_size
                    || updated.mtime.seconds != entry.pointee.mtime.seconds
                    || updated.mtime.nanoseconds != entry.pointee.mtime.nanoseconds else { continue }
            // Same path and stage, so the entry is replaced in place.
            try git2Check(git_index_add(index, &updated), context: "Match untouched file for checkout")
        }
        try git2Check(git_index_write(index), context: "Write private checkout index")
    }

    private static func changedPathsBetween(
        repo: OpaquePointer?,
        oldOID: UnsafePointer<git_oid>?,
        newOID: UnsafePointer<git_oid>?
    ) throws -> [String] {
        guard let repo, let oldOID, let newOID else { return [] }

        var oldOIDCopy = oldOID.pointee
        var newOIDCopy = newOID.pointee

        var oldCommit: OpaquePointer?
        defer { if let oldCommit { git_commit_free(oldCommit) } }
        try git2Check(git_commit_lookup(&oldCommit, repo, &oldOIDCopy), context: "Lookup old commit for changed paths")

        var newCommit: OpaquePointer?
        defer { if let newCommit { git_commit_free(newCommit) } }
        try git2Check(git_commit_lookup(&newCommit, repo, &newOIDCopy), context: "Lookup new commit for changed paths")

        var oldTree: OpaquePointer?
        defer { if let oldTree { git_tree_free(oldTree) } }
        try git2Check(git_commit_tree(&oldTree, oldCommit), context: "Read old tree for changed paths")

        var newTree: OpaquePointer?
        defer { if let newTree { git_tree_free(newTree) } }
        try git2Check(git_commit_tree(&newTree, newCommit), context: "Read new tree for changed paths")

        var diff: OpaquePointer?
        defer { if let diff { git_diff_free(diff) } }
        try git2Check(
            git_diff_tree_to_tree(&diff, repo, oldTree, newTree, nil),
            context: "Diff changed paths"
        )

        return diffPaths(diff)
    }

    private static func fetchOrigin(
        repo: OpaquePointer?,
        pat: String,
        cancellationSignal: LocalGitCancellationSignal? = nil
    ) throws {
        try cancellationSignal?.checkCancellation()
        var remote: OpaquePointer?
        defer { if let remote { git_remote_free(remote) } }
        try git2Check(git_remote_lookup(&remote, repo, "origin"), context: "Lookup remote")

        var fetchOpts = git_fetch_options()
        git_fetch_options_init(&fetchOpts, UInt32(GIT_FETCH_OPTIONS_VERSION))

        let remoteURL = git_remote_url(remote).map { String(cString: $0) }
        let ctx = CredentialContext(
            credentials: GitRemoteCredentials.fromTransportPayload(pat),
            remoteURL: remoteURL,
            cancellationSignal: cancellationSignal
        )
        ctx.progressPath = git_repository_workdir(repo).map { String(cString: $0) }
        let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
        defer { Unmanaged<CredentialContext>.fromOpaque(ctxPtr).release() }

        fetchOpts.callbacks.credentials = credentialCallback
        fetchOpts.callbacks.certificate_check = certificateCheckCallback
        fetchOpts.callbacks.transfer_progress = transferProgressCallback
        fetchOpts.callbacks.update_tips = updateTipsCallback
        fetchOpts.callbacks.payload = ctxPtr
        fetchOpts.follow_redirects = ctx.redirectPolicy

        try cancellationSignal?.checkCancellation()
        try git2TransportCheck(
            git_remote_fetch(remote, nil, &fetchOpts, nil),
            context: "Fetch",
            fallback: ctx.callbackErrorMessage,
            credentialContext: ctx,
            wrapping: LocalGitError.fetchFailed
        )
        try cancellationSignal?.checkCancellation()
    }

    private static func hasUncommittedChanges(
        repo: OpaquePointer?,
        cancellationSignal: LocalGitCancellationSignal? = nil,
        refreshingIndex: Bool = false
    ) throws -> Bool {
        // Reuse statusEntries so that spurious-rename filtering (NFC/NFD on
        // APFS) is applied consistently. A discrepancy between the two code
        // paths caused pulls to be blocked even when the health card showed
        // 0 changed/untracked files.
        return try !statusEntries(
            repo: repo, cancellationSignal: cancellationSignal, refreshingIndex: refreshingIndex
        ).isEmpty
    }

    /// With a `cancellationSignal`, throws `CancellationError` soon after it is
    /// cancelled. Each downloaded LFS file is hashed in full here, which can
    /// take longer than iOS lets a pull run in the background (issue #520).
    ///
    /// `refreshingIndex` writes the size and dates of files found unchanged to
    /// the repository's index. Only for an index no other Git client uses.
    private static func statusEntries(
        repo: OpaquePointer?,
        cancellationSignal: LocalGitCancellationSignal? = nil,
        refreshingIndex: Bool = false
    ) throws -> [GitStatusEntry] {
        var statusOpts = git_status_options()
        git_status_options_init(&statusOpts, UInt32(GIT_STATUS_OPTIONS_VERSION))
        statusOpts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        // Keep status checks fast for large Obsidian vaults. libgit2's rename
        // detection can turn a simple clean/dirty check into an expensive
        // all-files similarity scan; staging already handles renames as
        // delete+add, so status does not need to detect them eagerly.
        statusOpts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue
            | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue
        if refreshingIndex { statusOpts.flags |= GIT_STATUS_OPT_UPDATE_INDEX.rawValue }

        var statusList: OpaquePointer?
        defer { if let statusList { git_status_list_free(statusList) } }

        try git2Check(git_status_list_new(&statusList, repo, &statusOpts), context: "Read status entries")
        guard let statusList else { return [] }

        let repositoryURL = git_repository_workdir(repo).map {
            URL(fileURLWithPath: String(cString: $0), isDirectory: true)
        }
        defer { if let repositoryURL { GitLFSCleanStatusCacheStore.save(repositoryURL: repositoryURL) } }
        var lfsIndex: OpaquePointer?
        defer { if let lfsIndex { git_index_free(lfsIndex) } }
        if git_repository_index(&lfsIndex, repo) != 0 {
            lfsIndex = nil
        }

        let entryCount = Int(git_status_list_entrycount(statusList))
        var entries: [GitStatusEntry] = []
        entries.reserveCapacity(entryCount)

        for index in 0..<entryCount {
            try cancellationSignal?.checkCancellation()
            guard let entryPtr = git_status_byindex(statusList, index) else { continue }
            let entry = entryPtr.pointee
            let statusFlags = entry.status.rawValue

            let (path, oldPath): (String, String?) = {
                // For renames, capture both new and old paths so staging can
                // remove the old index entry in the same operation. libgit2
                // reports the rename on either the head_to_index delta
                // (staged rename) or the index_to_workdir delta (unstaged
                // workdir rename).
                if let delta = entry.head_to_index {
                    let deltaStatus = delta.pointee.status
                    let newPath = delta.pointee.new_file.path.map { String(cString: $0) }
                    let oldPath = delta.pointee.old_file.path.map { String(cString: $0) }
                    if let newPath {
                        let isRename = deltaStatus == GIT_DELTA_RENAMED
                        return (newPath, (isRename && oldPath != newPath) ? oldPath : nil)
                    }
                    if let oldPath {
                        return (oldPath, nil)
                    }
                }
                if let delta = entry.index_to_workdir {
                    let deltaStatus = delta.pointee.status
                    let newPath = delta.pointee.new_file.path.map { String(cString: $0) }
                    let oldPath = delta.pointee.old_file.path.map { String(cString: $0) }
                    if let newPath {
                        let isRename = deltaStatus == GIT_DELTA_RENAMED
                        return (newPath, (isRename && oldPath != newPath) ? oldPath : nil)
                    }
                    if let oldPath {
                        return (oldPath, nil)
                    }
                }
                return ("<unknown>", nil)
            }()

            // Case A — explicit fake rename: libgit2 returned different byte
            // forms (e.g. NFD old, NFC new) that normalise to the same NFC
            // path. Reclassify as untracked so the user can stage the file.
            let isFakeRename: Bool
            if let old = oldPath,
               path.precomposedStringWithCanonicalMapping == old.precomposedStringWithCanonicalMapping,
               path != old {
                isFakeRename = true
            } else {
                isFakeRename = false
            }

            // Case B — spurious rename: core.precomposeunicode normalised
            // BOTH delta paths to the same NFC form, so our closure set
            // oldPath = nil (paths appeared equal). The RENAMED flag is
            // still set even though nothing actually changed. Skip the entry
            // so the file does not appear as "Renamed" after a push where
            // the committed path (NFC) and the on-disk path (NFD) are the
            // same logical file. Only skip if no other meaningful flag
            // (e.g. WT_MODIFIED) remains after clearing the RENAMED bits.
            let hasSpuriousRename = (oldPath == nil) && (
                statusFlags & GIT_STATUS_WT_RENAMED.rawValue != 0 ||
                statusFlags & GIT_STATUS_INDEX_RENAMED.rawValue != 0
            )

            var effectiveFlags = statusFlags
            if isFakeRename {
                // Treat as a new untracked file so staging works.
                effectiveFlags &= ~GIT_STATUS_WT_RENAMED.rawValue
                effectiveFlags &= ~GIT_STATUS_INDEX_RENAMED.rawValue
                effectiveFlags |= GIT_STATUS_WT_NEW.rawValue
            } else if hasSpuriousRename {
                // Clear the artefact RENAMED bits; if nothing meaningful
                // remains the entry will be skipped below.
                effectiveFlags &= ~GIT_STATUS_WT_RENAMED.rawValue
                effectiveFlags &= ~GIT_STATUS_INDEX_RENAMED.rawValue
                if Self.mapIndexStatus(effectiveFlags) == nil &&
                   Self.mapWorkTreeStatus(effectiveFlags) == nil {
                    continue   // file is logically clean — omit from results
                }
            }

            let isCleanLFSFile = GitLFSService.isCleanHydratedLFSFile(
                repo: repo,
                index: lfsIndex,
                repositoryURL: repositoryURL,
                path: path,
                statusFlags: effectiveFlags,
                isCancelled: cancellationSignal.map { signal in { signal.isCancelled } }
            )
            // A cancelled check reads as "not clean"; never report that.
            try cancellationSignal?.checkCancellation()
            if isCleanLFSFile { continue }

            entries.append(
                GitStatusEntry(
                    // Normalise to NFC so paths from git objects (NFC) and
                    // from the APFS/HFS+ filesystem (NFD) compare equal.
                    // Without this, Korean/CJK filenames show as perpetually
                    // modified and never match UI path lookups.
                    path: path.precomposedStringWithCanonicalMapping,
                    indexStatus: mapIndexStatus(effectiveFlags),
                    workTreeStatus: mapWorkTreeStatus(effectiveFlags),
                    oldPath: isFakeRename ? nil : oldPath?.precomposedStringWithCanonicalMapping
                )
            )
        }

        return entries
    }

    private static func mapIndexStatus(_ flags: UInt32) -> GitFileStatusKind? {
        if flags & GIT_STATUS_CONFLICTED.rawValue != 0 { return .conflicted }
        if flags & GIT_STATUS_INDEX_NEW.rawValue != 0 { return .added }
        if flags & GIT_STATUS_INDEX_MODIFIED.rawValue != 0 { return .modified }
        if flags & GIT_STATUS_INDEX_DELETED.rawValue != 0 { return .deleted }
        if flags & GIT_STATUS_INDEX_RENAMED.rawValue != 0 { return .renamed }
        if flags & GIT_STATUS_INDEX_TYPECHANGE.rawValue != 0 { return .typeChanged }
        return nil
    }

    private static func mapWorkTreeStatus(_ flags: UInt32) -> GitFileStatusKind? {
        if flags & GIT_STATUS_CONFLICTED.rawValue != 0 { return .conflicted }
        if flags & GIT_STATUS_WT_NEW.rawValue != 0 { return .untracked }
        if flags & GIT_STATUS_WT_MODIFIED.rawValue != 0 { return .modified }
        if flags & GIT_STATUS_WT_DELETED.rawValue != 0 { return .deleted }
        if flags & GIT_STATUS_WT_RENAMED.rawValue != 0 { return .renamed }
        if flags & GIT_STATUS_WT_TYPECHANGE.rawValue != 0 { return .typeChanged }
        return nil
    }

    private static func syncState(repo: OpaquePointer?, head: OpaquePointer?) -> RepoSyncState {
        guard let head, let localOID = git_reference_target(head) else { return .unknown }

        var upstreamRef: OpaquePointer?
        defer { if let upstreamRef { git_reference_free(upstreamRef) } }

        let upstreamCode = git_branch_upstream(&upstreamRef, head)
        if upstreamCode != 0 {
            return .unknown
        }

        guard let upstreamRef, let upstreamOID = git_reference_target(upstreamRef) else {
            return .unknown
        }

        var ahead: Int = 0
        var behind: Int = 0
        if git_graph_ahead_behind(&ahead, &behind, repo, localOID, upstreamOID) < 0 {
            return .unknown
        }

        if ahead > 0 && behind > 0 { return .diverged }
        if ahead > 0 { return .ahead }
        if behind > 0 { return .behind }
        return .upToDate
    }

    private static func countFiles(in directory: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var count = 0
        for case let url as URL in enumerator {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if !isDir { count += 1 }
        }
        return count
    }
}

// MARK: - Remote Connection Pre-flight

/// Result of an `ls-remote`-style connection check.
struct RemoteConnectionCheck: Sendable, Equatable {
    /// Number of refs the remote advertised.
    let refCount: Int
    /// Branch the remote's HEAD points to, when advertised.
    let defaultBranch: String?
    /// Advertised branch names, excluding tags and HEAD aliases.
    let branchNames: [String]
}

extension LocalGitService {
    /// Connects to `remoteURL` with the same credential and host-key callbacks
    /// as clone, lists the advertised refs, and disconnects. Nothing is written
    /// to disk. Throws `LocalGitError.sshHostKeyTrustRequired` for an untrusted
    /// SSH host key and `authenticationFailed` when credentials are rejected.
    static func checkRemoteConnection(remoteURL: String, pat: String) async throws -> RemoteConnectionCheck {
        _ = initOnce
        let pat = payload(pat, scopedIfNeededTo: remoteURL)
        return try await Task.detached {
            let ctx = CredentialContext(credentials: GitRemoteCredentials.fromTransportPayload(pat), remoteURL: remoteURL)
            let ctxPtr = Unmanaged.passRetained(ctx).toOpaque()
            defer { Unmanaged<CredentialContext>.fromOpaque(ctxPtr).release() }

            var remote: OpaquePointer?
            defer { if let remote { git_remote_free(remote) } }
            try git2Check(git_remote_create_anonymous(&remote, nil, remoteURL), context: "Open remote")

            var connectOpts = git_remote_connect_options()
            git_remote_connect_options_init(&connectOpts, UInt32(GIT_REMOTE_CONNECT_OPTIONS_VERSION))
            connectOpts.callbacks.credentials = credentialCallback
            connectOpts.callbacks.certificate_check = certificateCheckCallback
            connectOpts.callbacks.payload = ctxPtr
            connectOpts.follow_redirects = ctx.redirectPolicy

            try git2TransportCheck(
                git_remote_connect_ext(remote, GIT_DIRECTION_FETCH, &connectOpts),
                context: "Connect to remote",
                credentialContext: ctx,
                wrapping: LocalGitError.cloneFailed
            )
            defer { git_remote_disconnect(remote) }

            var heads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
            var headCount: Int = 0
            try git2Check(git_remote_ls(&heads, &headCount, remote), context: "List remote refs")

            var defaultBranch: String?
            var buf = git_buf()
            if git_remote_default_branch(&buf, remote) == 0, let ptr = buf.ptr {
                let ref = String(cString: ptr)
                defaultBranch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            }
            git_buf_dispose(&buf)

            let branchNames = (0..<headCount).compactMap { index -> String? in
                guard let head = heads?[index], let name = head.pointee.name else { return nil }
                let ref = String(cString: name)
                guard ref.hasPrefix("refs/heads/") else { return nil }
                return String(ref.dropFirst("refs/heads/".count))
            }
            return RemoteConnectionCheck(refCount: headCount, defaultBranch: defaultBranch, branchNames: branchNames)
        }.value
    }
}

// MARK: - Sync States (push rejection, offline queue, notifications)

/// Result of comparing this iPhone's branch with the freshly fetched
/// remote-tracking branch since their merge base.
struct IncomingChangesAnalysis: Sendable, Equatable {
    let branch: String
    let localCommitSHA: String
    let remoteCommitSHA: String
    let aheadBy: Int
    let behindBy: Int
    /// Paths changed on this iPhone since the merge base.
    let localPaths: [String]
    /// Paths changed on the remote since the merge base.
    let remotePaths: [String]
    /// Newest first, capped.
    let incomingCommits: [GitCommitSummary]

    var overlappingPaths: [String] {
        let theirs = Set(remotePaths)
        return localPaths.filter { theirs.contains($0) }
    }
}

struct GitIndexLockStatus: Sendable, Equatable {
    let lockPath: String
    let modifiedAt: Date?
    let size: Int64

    var fileName: String { (lockPath as NSString).lastPathComponent }
    var isIndexLock: Bool { fileName == "index.lock" }
}

struct LocalAheadBehind: Sendable, Equatable {
    let branch: String
    let ahead: Int
    let behind: Int
}

struct CommitRangeSummary: Sendable, Equatable {
    let count: Int
    let newestAuthor: String?
}

extension LocalGitService {
    /// Fetches origin and compares HEAD with `origin/<branch>` since the merge
    /// base. Read-only apart from updating remote-tracking refs.
    func analyzeIncomingChanges(pat: String) async throws -> IncomingChangesAnalysis {
        let path = self.localURL.path
        let cancellationSignal = LocalGitCancellationSignal()
        let operation = Task.detached { () throws -> IncomingChangesAnalysis in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            try Self.fetchOrigin(repo: repo, pat: pat, cancellationSignal: cancellationSignal)
            return try Self.analyzeAgainstUpstream(repo: repo)
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            cancellationSignal.cancel()
            operation.cancel()
        }
    }

    // MARK: - Stale index lock recovery (issue #66)

    /// Minimum age before a lock may be removed from the app, so a lock that
    /// another Git client created a moment ago is never mistaken for stale.
    static let staleIndexLockMinimumAge: TimeInterval = 5

    /// Reports `<gitdir>/index.lock` when it exists. GitSync.md always removes
    /// its own locks when an operation finishes, so a lingering one was left
    /// behind by an interrupted operation (the app suspended or killed
    /// mid-write) or is held by another Git app.
    func indexLockStatus() async -> GitIndexLockStatus? {
        let url = localURL
        return await Task.detached { Self.indexLockStatus(localURL: url) }.value
    }

    /// Whether the repository holds lock files this app left behind that the
    /// next leased operation would clear (`GitOwnLockJournal.staleOwnLockPaths`).
    /// Reads only; safe without the lease.
    func hasOwnStaleLocks() async -> Bool {
        let url = localURL
        return await Task.detached {
            let gitDir = Self.gitDirectoryPath(localURL: url)
            guard FileManager.default.fileExists(atPath: gitDir + GitOwnLockJournal.fileName) else { return false }
            return !GitOwnLockJournal.staleOwnLockPaths(gitDir: gitDir).isEmpty
        }.value
    }

    /// Removes a stale `index.lock` after the user confirmed it. Callers must
    /// hold the repository lease so no in-app Git operation is running. The
    /// lock is only removed if it is the same file the user was shown
    /// (`expected`) and is older than `staleIndexLockMinimumAge`; otherwise
    /// another writer may own it and `.indexLocked` is thrown.
    func removeStaleIndexLock(expected: GitIndexLockStatus, now: Date = Date()) async throws {
        let url = localURL
        try await Task.detached {
            guard let current = Self.indexLockStatus(localURL: url) else { return }
            guard current == expected,
                  let modifiedAt = current.modifiedAt,
                  now.timeIntervalSince(modifiedAt) >= Self.staleIndexLockMinimumAge else {
                throw LocalGitError.indexLocked
            }
            do {
                try FileManager.default.removeItem(atPath: current.lockPath)
            } catch CocoaError.fileNoSuchFile {
                return
            }
        }.value
    }

    /// `index.lock` first, then `HEAD.lock` and branch ref locks under
    /// `refs/heads` (issue #50 report 2: an interrupted fast-forward left
    /// `HEAD.lock` and `refs/heads/main.lock`, blocking every later pull).
    private static func indexLockStatus(localURL: URL) -> GitIndexLockStatus? {
        let gitDir = gitDirectoryPath(localURL: localURL)
        // Locks this app left behind in an earlier, crashed run are not
        // reported: every Git operation removes them when it takes the
        // repository lease (`recoverOwnStaleLocks`, issue #180), and
        // `AppState.refreshIndexLockStatus` clears them before calling this
        // when the repository is idle, so only foreign locks, and own locks
        // whose removal failed, reach the user.
        // This is a status query that runs without the lease, so it never
        // removes or moves anything itself.
        let ownStale = Set(GitOwnLockJournal.staleOwnLockPaths(gitDir: gitDir).map(Self.resolvedPath))
        let fm = FileManager.default
        var candidates = [gitDir + "index.lock", gitDir + "HEAD.lock"]
        let heads = URL(fileURLWithPath: gitDir + "refs/heads", isDirectory: true)
        if let enumerator = fm.enumerator(at: heads, includingPropertiesForKeys: [.isRegularFileKey],
                                          options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator where url.pathExtension == "lock" {
                candidates.append(url.path)
            }
        }
        for lockPath in candidates where !ownStale.contains(Self.resolvedPath(lockPath)) {
            guard let attributes = try? fm.attributesOfItem(atPath: lockPath),
                  attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            return GitIndexLockStatus(
                lockPath: lockPath,
                modifiedAt: attributes[.modificationDate] as? Date,
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0
            )
        }
        return nil
    }

    /// Clears the lock files an earlier, interrupted run of this app left in
    /// the repository at `localURL` (`GitOwnLockJournal.recoverStaleLocks`).
    /// `RepositoryOperationCoordinator` calls it each time it grants the
    /// repository lease, so every Git operation starts without them, not only
    /// the ones that take a ref or index lock themselves. A folder with no
    /// Git directory or no journal is left untouched.
    nonisolated static func recoverOwnStaleLocks(localURL: URL) {
        let dotGit = localURL.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return }
        // A plain `.git` folder needs no libgit2 lookup; a `.git` file
        // (worktree, submodule) points elsewhere.
        let gitDir = isDirectory.boolValue ? dotGit.path + "/" : gitDirectoryPath(localURL: localURL)
        guard FileManager.default.fileExists(atPath: gitDir + GitOwnLockJournal.fileName) else { return }
        GitOwnLockJournal.recoverStaleLocks(gitDir: gitDir)
    }

    /// `path` with symlinks resolved (`/var` → `/private/var`), so lock paths
    /// from the enumerator and from the journal compare equal.
    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The repository's Git directory with a trailing slash. Asks libgit2 so a
    /// `.git` file pointing elsewhere (worktrees, submodules) is honoured.
    private static func gitDirectoryPath(localURL: URL) -> String {
        var repo: OpaquePointer?
        defer { if let repo { git_repository_free(repo) } }
        if git_repository_open(&repo, localURL.path) == 0,
           let raw = git_repository_path(repo) {
            let path = String(cString: raw)
            return path.hasSuffix("/") ? path : path + "/"
        }
        return localURL.appendingPathComponent(".git", isDirectory: true).path + "/"
    }

    /// Local-only ahead/behind against the last fetched remote-tracking ref.
    func localAheadBehind() async -> LocalAheadBehind? {
        let path = self.localURL.path
        return await Task.detached { () -> LocalAheadBehind? in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            guard git_repository_open(&repo, path) == 0 else { return nil }
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            guard git_repository_head(&head, repo) == 0,
                  let localOID = git_reference_target(head) else { return nil }
            let branch = git_reference_shorthand(head).map { String(cString: $0) } ?? ""
            var upstream: OpaquePointer?
            defer { if let upstream { git_reference_free(upstream) } }
            guard git_reference_lookup(&upstream, repo, "refs/remotes/origin/\(branch)") == 0,
                  let upstreamOID = git_reference_target(upstream) else {
                return LocalAheadBehind(branch: branch, ahead: 0, behind: 0)
            }
            var ahead = 0
            var behind = 0
            guard git_graph_ahead_behind(&ahead, &behind, repo, localOID, upstreamOID) == 0 else { return nil }
            return LocalAheadBehind(branch: branch, ahead: ahead, behind: behind)
        }.value
    }

    /// Unified patch of what the remote changed since the merge base
    /// (optionally limited to one path). Uses the last fetched tracking ref.
    func incomingPatch(path filePath: String? = nil) async throws -> String {
        let path = self.localURL.path
        return try await Task.detached { () throws -> String in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            let (localOID, remoteOID, _) = try Self.headAndUpstream(repo: repo)
            var base = git_oid()
            var local = localOID
            var remote = remoteOID
            try git2Check(git_merge_base(&base, repo, &local, &remote), context: "Find merge base")
            let baseTree = try Self.tree(for: base, repo: repo)
            defer { git_tree_free(baseTree) }
            let remoteTree = try Self.tree(for: remoteOID, repo: repo)
            defer { git_tree_free(remoteTree) }

            var options = git_diff_options()
            git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION))
            var pathStorage: UnsafeMutablePointer<CChar>?
            let pathArray = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
            defer {
                pathArray.deallocate()
                if let pathStorage { free(pathStorage) }
            }
            if let filePath {
                pathStorage = strdup(filePath)
                pathArray[0] = pathStorage
                options.pathspec = git_strarray(strings: pathArray, count: 1)
                options.flags |= GIT_DIFF_DISABLE_PATHSPEC_MATCH.rawValue
            }
            var diff: OpaquePointer?
            try git2Check(git_diff_tree_to_tree(&diff, repo, baseTree, remoteTree, &options), context: "Diff incoming")
            guard let diff else { return "" }
            defer { git_diff_free(diff) }
            let collector = DiffPrintCollector()
            let collectorPtr = Unmanaged.passRetained(collector).toOpaque()
            defer { Unmanaged<DiffPrintCollector>.fromOpaque(collectorPtr).release() }
            try git2Check(
                git_diff_print(diff, GIT_DIFF_FORMAT_PATCH, diffPrintCallback, collectorPtr),
                context: "Render incoming diff"
            )
            return collector.output
        }.value
    }

    /// Creates `refs/heads/<name>` at HEAD (without switching to it) and
    /// publishes it to origin under the same name. Never force-pushes: an
    /// existing local or remote branch with that name fails the operation.
    func pushHeadToNewBranch(name: String, pat: String) async throws {
        let path = self.localURL.path
        let cancellationSignal = LocalGitCancellationSignal()
        let operation = Task.detached { () throws -> Void in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            try Self.ensurePushServerAllowed(repo: repo, pat: pat)

            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            guard let headOIDPointer = git_reference_target(head) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for push"))
            }
            var headOID = headOIDPointer.pointee
            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            try git2Check(git_commit_lookup(&headCommit, repo, &headOID), context: "Lookup HEAD commit")

            var branchRef: OpaquePointer?
            defer { if let branchRef { git_reference_free(branchRef) } }
            let createCode = git_branch_create(&branchRef, repo, name, headCommit, 0)
            if createCode == GIT_EEXISTS.rawValue { throw LocalGitError.branchAlreadyExists(name) }
            try git2Check(createCode, context: "Create branch")

            var pushRemote: OpaquePointer?
            defer {
                cancellationSignal.unregister(remote: pushRemote)
                if let pushRemote { git_remote_free(pushRemote) }
            }
            guard git_remote_lookup(&pushRemote, repo, "origin") == 0 else {
                throw LocalGitError.pushFailed(String(localized: "No remote 'origin' configured."))
            }
            cancellationSignal.register(remote: pushRemote)
            try cancellationSignal.checkCancellation()

            var pushOpts = git_push_options()
            git_push_options_init(&pushOpts, UInt32(GIT_PUSH_OPTIONS_VERSION))
            let remoteURL = Self.pushURL(of: pushRemote)
            let pushCtx = PushContext(
                credentials: GitRemoteCredentials.fromTransportPayload(pat),
                remoteURL: remoteURL,
                cancellationSignal: cancellationSignal
            )
            pushCtx.progressPath = path
            let destinationRef = "refs/heads/\(name)"
            pushCtx.expectedDestinationRef = destinationRef
            pushCtx.expectedLocalOID = headOID
            pushCtx.expectedRemoteOID = git_oid() // new branch: remote side must be zero
            let pushCtxPtr = Unmanaged.passRetained(pushCtx).toOpaque()
            defer { Unmanaged<PushContext>.fromOpaque(pushCtxPtr).release() }
            pushOpts.callbacks.credentials = pushCredentialCallback
            pushOpts.callbacks.certificate_check = certificateCheckCallback
            pushOpts.callbacks.push_transfer_progress = pushTransferProgressCallback
            pushOpts.callbacks.push_negotiation = pushNegotiationCallback
            pushOpts.callbacks.push_update_reference = pushUpdateReferenceCallback
            pushOpts.callbacks.payload = pushCtxPtr
            pushOpts.follow_redirects = pushCtx.redirectPolicy

            let refspecCStr = strdup("\(destinationRef):\(destinationRef)")!
            defer { free(refspecCStr) }
            let refStringsPtr = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 1)
            defer { refStringsPtr.deallocate() }
            refStringsPtr[0] = refspecCStr
            var refspecs = git_strarray(strings: refStringsPtr, count: 1)
            let pushCode = git_remote_push(pushRemote, &refspecs, &pushOpts)
            if !pushCtx.rejectedRefs.isEmpty {
                throw LocalGitError.pushFailed(
                    pushCtx.rejectedRefs.map { "\($0.refname): \($0.reason)" }.joined(separator: "; ")
                )
            }
            guard pushCtx.acceptedRefs.contains(destinationRef) else {
                if pushCode < 0 {
                    try git2TransportCheck(
                        pushCode,
                        context: "Push to origin",
                        fallback: pushCtx.callbackErrorMessage,
                        credentialContext: pushCtx,
                        wrapping: LocalGitError.pushFailed
                    )
                }
                throw LocalGitError.pushFailed(
                    String(localized: "Origin did not confirm that the branch was published. Publication status is unknown.")
                )
            }
        }
        try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            cancellationSignal.cancel()
            operation.cancel()
        }
    }

    /// Number of commits reachable from `newSHA` but not `oldSHA`, plus the
    /// newest one's author. Local-only.
    func commitRange(from oldSHA: String, to newSHA: String) async -> CommitRangeSummary? {
        let path = self.localURL.path
        return await Task.detached { () -> CommitRangeSummary? in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            guard git_repository_open(&repo, path) == 0,
                  var newOID = try? Self.oid(hex: newSHA, context: "Read new commit") else { return nil }
            var walk: OpaquePointer?
            defer { if let walk { git_revwalk_free(walk) } }
            guard git_revwalk_new(&walk, repo) == 0, git_revwalk_push(walk, &newOID) == 0 else { return nil }
            if !oldSHA.isEmpty, var oldOID = try? Self.oid(hex: oldSHA, context: "Read old commit") {
                _ = git_revwalk_hide(walk, &oldOID)
            }
            var count = 0
            var oid = git_oid()
            while count < 500, git_revwalk_next(&oid, walk) == 0 { count += 1 }
            var newest: OpaquePointer?
            defer { if let newest { git_commit_free(newest) } }
            var author: String?
            if git_commit_lookup(&newest, repo, &newOID) == 0 {
                author = git_commit_author(newest)?.pointee.name.map { String(cString: $0) }
            }
            return CommitRangeSummary(count: count, newestAuthor: author)
        }.value
    }

    /// Undoes the most recent commit while keeping its changes staged
    /// (`git reset --soft HEAD~1`). Refuses unless HEAD is still exactly
    /// `expectedHeadSHA` and that commit has not reached the remote-tracking
    /// branch — published history is never rewritten.
    func undoUnpushedCommit(expectedHeadSHA: String) async throws {
        let path = self.localURL.path
        try await Task.detached { () throws -> Void in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            guard let headOIDPointer = git_reference_target(head) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD"))
            }
            var headOID = headOIDPointer.pointee
            guard oidToHex(&headOID) == expectedHeadSHA else {
                throw LocalGitError.commitFailed(String(localized: "The branch moved since that commit, so it can't be undone here."))
            }
            let branch = git_reference_shorthand(head).map { String(cString: $0) } ?? ""
            var upstream: OpaquePointer?
            defer { if let upstream { git_reference_free(upstream) } }
            if git_reference_lookup(&upstream, repo, "refs/remotes/origin/\(branch)") == 0,
               let upstreamOID = git_reference_target(upstream) {
                if git_oid_equal(upstreamOID, &headOID) != 0
                    || git_graph_descendant_of(repo, upstreamOID, &headOID) == 1 {
                    throw LocalGitError.commitFailed(String(localized: "That commit is already on the remote, so it can't be undone here."))
                }
            }
            var commit: OpaquePointer?
            defer { if let commit { git_commit_free(commit) } }
            try git2Check(git_commit_lookup(&commit, repo, &headOID), context: "Lookup HEAD commit")
            guard git_commit_parentcount(commit) == 1 else {
                throw LocalGitError.commitFailed(String(localized: "Only a single-parent commit can be undone."))
            }
            var parent: OpaquePointer?
            defer { if let parent { git_commit_free(parent) } }
            try git2Check(git_commit_parent(&parent, commit, 0), context: "Lookup parent commit")
            try git2Check(git_reset(repo, parent, GIT_RESET_SOFT, nil), context: "Soft reset")
        }.value
    }

    // MARK: Reset

    /// What a reset would do, shown before the person confirms.
    struct ResetPreview: Sendable, Equatable {
        /// Commits on the current branch that are not reachable from the target.
        let droppedCommitCount: Int
        /// True when any dropped commit is already on the remote-tracking branch.
        let dropsPushedCommits: Bool
    }

    /// Counts what moving the current branch to `targetSHA` would drop.
    func resetPreview(to targetSHA: String) async throws -> ResetPreview {
        let path = self.localURL.path
        return try await Task.detached { () throws -> ResetPreview in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            var target = try Self.oid(hex: targetSHA, context: "Read reset target")
            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            guard let headPtr = git_reference_target(head) else {
                throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD"))
            }
            var headOID = headPtr.pointee
            var walk: OpaquePointer?
            defer { if let walk { git_revwalk_free(walk) } }
            try git2Check(git_revwalk_new(&walk, repo), context: "Walk history")
            try git2Check(git_revwalk_push(walk, &headOID), context: "Walk history")
            _ = git_revwalk_hide(walk, &target)
            var dropped: [git_oid] = []
            var oid = git_oid()
            while dropped.count < 1000, git_revwalk_next(&oid, walk) == 0 { dropped.append(oid) }

            var pushed = false
            let branch = git_reference_shorthand(head).map { String(cString: $0) } ?? ""
            var upstream: OpaquePointer?
            defer { if let upstream { git_reference_free(upstream) } }
            if git_reference_lookup(&upstream, repo, "refs/remotes/origin/\(branch)") == 0,
               let upstreamOID = git_reference_target(upstream) {
                for var commit in dropped {
                    if git_oid_equal(upstreamOID, &commit) != 0
                        || git_graph_descendant_of(repo, upstreamOID, &commit) == 1 {
                        pushed = true
                        break
                    }
                }
            }
            return ResetPreview(droppedCommitCount: dropped.count, dropsPushedCommits: pushed)
        }.value
    }

    /// `git reset --soft|--mixed|--hard <commit>` on the current branch.
    func resetCurrentBranch(to targetSHA: String, mode: GitResetMode) async throws {
        try await performReset(targetSHA: targetSHA, mode: mode, toRemote: false)
    }

    /// `git reset --hard origin/<branch>`: makes the branch match the last
    /// fetched remote state. Does not fetch.
    func resetToRemote() async throws {
        try await performReset(targetSHA: nil, mode: .hard, toRemote: true)
    }

    private func performReset(targetSHA: String?, mode: GitResetMode, toRemote: Bool) async throws {
        let localURL = self.localURL
        let cancellationSignal = LocalGitCancellationSignal()
        try await withTaskCancellationHandler {
            try await Task.detached {
                try cancellationSignal.checkCancellation()
                var repo: OpaquePointer?
                defer { if let repo { git_repository_free(repo) } }
                try git2Check(git_repository_open(&repo, localURL.path), context: "Open repo")
                if git_repository_head_detached(repo) == 1 { throw LocalGitError.detachedHead }
                if git_repository_state(repo) != Int32(GIT_REPOSITORY_STATE_NONE.rawValue) {
                    throw LocalGitError.commitFailed(
                        String(localized: "Finish or abort the merge or rebase in progress before resetting.")
                    )
                }
                var index: OpaquePointer?
                defer { if let index { git_index_free(index) } }
                try git2Check(git_repository_index(&index, repo), context: "Get index")
                let indexLock = try await GitIndexFileLock.acquire(
                    index: index, waitTimeout: 2, cancellationSignal: cancellationSignal, journalsItself: true
                )
                defer { indexLock.release() }
                try git2Check(git_index_read(index, 1), context: "Refresh index for reset")

                var targetOID: git_oid
                if toRemote {
                    let (_, remote, _) = try Self.headAndUpstream(repo: repo)
                    targetOID = remote
                } else {
                    targetOID = try Self.oid(hex: targetSHA ?? "", context: "Read reset target")
                }
                var commit: OpaquePointer?
                defer { if let commit { git_commit_free(commit) } }
                guard git_commit_lookup(&commit, repo, &targetOID) == 0 else {
                    throw LocalGitError.commitFailed(String(localized: "That commit isn't in this repository."))
                }
                try cancellationSignal.checkCancellation()
                // git_reset takes the index lock itself; ours is released first.
                indexLock.release()
                var opts = git_checkout_options()
                git_checkout_options_init(&opts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
                opts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
                let resetType: git_reset_t
                switch mode {
                case .soft: resetType = GIT_RESET_SOFT
                case .mixed: resetType = GIT_RESET_MIXED
                case .hard: resetType = GIT_RESET_HARD
                }
                try git2Check(git_reset(repo, commit, resetType, &opts), context: "Reset branch")
            }.value
        } onCancel: {
            cancellationSignal.cancel()
        }
    }

    // MARK: Helpers

    private static func headAndUpstream(repo: OpaquePointer?) throws -> (git_oid, git_oid, String) {
        var head: OpaquePointer?
        defer { if let head { git_reference_free(head) } }
        try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
        guard let localOID = git_reference_target(head) else {
            throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD"))
        }
        let branch = git_reference_shorthand(head).map { String(cString: $0) } ?? "main"
        var upstream: OpaquePointer?
        defer { if let upstream { git_reference_free(upstream) } }
        let code = git_reference_lookup(&upstream, repo, "refs/remotes/origin/\(branch)")
        if code == GIT_ENOTFOUND.rawValue { throw LocalGitError.pullRemoteBranchMissing(branch) }
        try git2Check(code, context: "Read remote-tracking branch")
        guard let remoteOID = git_reference_target(upstream) else {
            throw LocalGitError.pullRemoteBranchMissing(branch)
        }
        return (localOID.pointee, remoteOID.pointee, branch)
    }

    private static func tree(for commitOID: git_oid, repo: OpaquePointer?) throws -> OpaquePointer? {
        var oid = commitOID
        var commit: OpaquePointer?
        defer { if let commit { git_commit_free(commit) } }
        try git2Check(git_commit_lookup(&commit, repo, &oid), context: "Lookup commit")
        var tree: OpaquePointer?
        try git2Check(git_commit_tree(&tree, commit), context: "Lookup commit tree")
        return tree
    }

    private static func changedPaths(repo: OpaquePointer?, from oldOID: git_oid, to newOID: git_oid) throws -> [String] {
        var a = oldOID
        var b = newOID
        if git_oid_equal(&a, &b) != 0 { return [] }
        let oldTree = try tree(for: oldOID, repo: repo)
        defer { git_tree_free(oldTree) }
        let newTree = try tree(for: newOID, repo: repo)
        defer { git_tree_free(newTree) }
        var diff: OpaquePointer?
        try git2Check(git_diff_tree_to_tree(&diff, repo, oldTree, newTree, nil), context: "Diff trees")
        guard let diff else { return [] }
        defer { git_diff_free(diff) }
        var paths: [String] = []
        for i in 0..<git_diff_num_deltas(diff) {
            guard let delta = git_diff_get_delta(diff, i)?.pointee else { continue }
            if let newPath = delta.new_file.path {
                paths.append(String(cString: newPath))
            } else if let oldPath = delta.old_file.path {
                paths.append(String(cString: oldPath))
            }
        }
        return paths
    }

    private static func analyzeAgainstUpstream(repo: OpaquePointer?) throws -> IncomingChangesAnalysis {
        let (localOID, remoteOID, branch) = try headAndUpstream(repo: repo)
        var local = localOID
        var remote = remoteOID
        var ahead = 0
        var behind = 0
        try git2Check(git_graph_ahead_behind(&ahead, &behind, repo, &local, &remote), context: "Compare branches")
        var base = git_oid()
        try git2Check(git_merge_base(&base, repo, &local, &remote), context: "Find merge base")
        let localPaths = try changedPaths(repo: repo, from: base, to: localOID)
        let remotePaths = try changedPaths(repo: repo, from: base, to: remoteOID)

        var commits: [GitCommitSummary] = []
        var walk: OpaquePointer?
        defer { if let walk { git_revwalk_free(walk) } }
        if git_revwalk_new(&walk, repo) == 0 {
            git_revwalk_sorting(walk, UInt32(GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue))
            _ = git_revwalk_push(walk, &remote)
            _ = git_revwalk_hide(walk, &local)
            var oid = git_oid()
            while commits.count < 50, git_revwalk_next(&oid, walk) == 0 {
                var commit: OpaquePointer?
                defer { if let commit { git_commit_free(commit) } }
                var lookup = oid
                guard git_commit_lookup(&commit, repo, &lookup) == 0 else { continue }
                let message = git_commit_message(commit).map { String(cString: $0) } ?? ""
                let author = git_commit_author(commit)
                let hex = oidToHex(&lookup)
                commits.append(GitCommitSummary(
                    oid: hex,
                    shortOID: String(hex.prefix(7)),
                    message: message.components(separatedBy: .newlines).first ?? message,
                    authorName: author?.pointee.name.map { String(cString: $0) } ?? "",
                    authorEmail: author?.pointee.email.map { String(cString: $0) } ?? "",
                    authoredDate: dateFromSignature(author)
                ))
            }
        }
        return IncomingChangesAnalysis(
            branch: branch,
            localCommitSHA: oidToHex(&local),
            remoteCommitSHA: oidToHex(&remote),
            aheadBy: ahead,
            behindBy: behind,
            localPaths: localPaths,
            remotePaths: remotePaths,
            incomingCommits: commits
        )
    }
}

// MARK: - Tide: file history & commit lookup

extension LocalGitService {
    /// Commits that changed `path`, newest first. A commit counts when the
    /// tree entry at `path` differs from every parent's (content, mode, adds, deletes); merges whose
    /// entry matches a parent are skipped and the commits they brought in are listed.
    /// A folder's tree entry changes with anything inside it, so `path` can be a folder too.
    func fileHistory(path: String, limit: Int = 200) async throws -> [GitCommitSummary] {
        let repoPath = self.localURL.path
        // Git tree paths are byte-exact; normalizing Unicode can select a different entry.
        let target = path
        let safeLimit = max(0, limit)

        return try await Task.detached {
            guard safeLimit > 0 else { return [] }
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var walk: OpaquePointer?
            defer { if let walk { git_revwalk_free(walk) } }
            try git2Check(git_revwalk_new(&walk, repo), context: "Create revwalk")
            git_revwalk_sorting(walk, UInt32(GIT_SORT_TOPOLOGICAL.rawValue | GIT_SORT_TIME.rawValue))
            let pushHeadCode = git_revwalk_push_head(walk)
            if pushHeadCode == GIT_EUNBORNBRANCH.rawValue || pushHeadCode == GIT_ENOTFOUND.rawValue {
                return []
            }
            try git2Check(pushHeadCode, context: "Push HEAD to revwalk")

            /// Identity and mode of the exact tree entry, nil when absent.
            func entryState(in commit: OpaquePointer?) -> (oid: git_oid, mode: UInt32)? {
                guard let commit else { return nil }
                var tree: OpaquePointer?
                defer { if let tree { git_tree_free(tree) } }
                guard git_commit_tree(&tree, commit) == 0 else { return nil }
                var entry: OpaquePointer?
                defer { if let entry { git_tree_entry_free(entry) } }
                guard git_tree_entry_bypath(&entry, tree, target) == 0,
                      let oid = git_tree_entry_id(entry) else { return nil }
                return (oid.pointee, git_tree_entry_filemode(entry).rawValue)
            }

            var summaries: [GitCommitSummary] = []
            var oid = git_oid()
            var scanned = 0
            while summaries.count < safeLimit, scanned < 5000 {
                let next = git_revwalk_next(&oid, walk)
                if next == GIT_ITEROVER.rawValue { break }
                try git2Check(next, context: "Read next commit from history")
                scanned += 1

                var commit: OpaquePointer?
                defer { if let commit { git_commit_free(commit) } }
                var oidCopy = oid
                guard git_commit_lookup(&commit, repo, &oidCopy) == 0 else { continue }

                // Like `git log -- path` and JGit's path filter: walk every parent, and
                // skip a commit whose entry matches any parent (merges that bring nothing new).
                let own = entryState(in: commit)
                let parentCount = git_commit_parentcount(commit)
                var changed = true
                if parentCount == 0 {
                    changed = own != nil
                } else {
                    for index in 0..<parentCount {
                        var parent: OpaquePointer?
                        defer { if let parent { git_commit_free(parent) } }
                        guard git_commit_parent(&parent, commit, index) == 0 else { continue }
                        let same: Bool
                        switch (own, entryState(in: parent)) {
                        case (nil, nil): same = true
                        case (var a?, var b?): same = a.mode == b.mode && git_oid_equal(&a.oid, &b.oid) != 0
                        default: same = false
                        }
                        if same { changed = false; break }
                    }
                }
                guard changed else { continue }

                let fullMessage = git_commit_message(commit).map { String(cString: $0) } ?? ""
                let author = git_commit_author(commit)
                let hex = oidToHex(&oidCopy)
                summaries.append(GitCommitSummary(
                    oid: hex,
                    shortOID: String(hex.prefix(7)),
                    message: fullMessage.components(separatedBy: .newlines).first ?? fullMessage,
                    authorName: author?.pointee.name.map { String(cString: $0) } ?? "",
                    authorEmail: author?.pointee.email.map { String(cString: $0) } ?? "",
                    authoredDate: Self.dateFromSignature(author)
                ))
            }
            return summaries
        }.value
    }

    /// The commit a revision resolves to ("MERGE_HEAD", "@{upstream}", …), or nil.
    func commitSummary(revision: String) async throws -> GitCommitSummary? {
        let repoPath = self.localURL.path
        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var object: OpaquePointer?
            defer { if let object { git_object_free(object) } }
            guard git_revparse_single(&object, repo, revision) == 0 else { return nil }
            var commitObject: OpaquePointer?
            defer { if let commitObject { git_object_free(commitObject) } }
            guard git_object_peel(&commitObject, object, GIT_OBJECT_COMMIT) == 0,
                  let oidPtr = git_object_id(commitObject) else { return nil }
            var oid = oidPtr.pointee
            var commit: OpaquePointer?
            defer { if let commit { git_commit_free(commit) } }
            guard git_commit_lookup(&commit, repo, &oid) == 0 else { return nil }
            let fullMessage = git_commit_message(commit).map { String(cString: $0) } ?? ""
            let author = git_commit_author(commit)
            let hex = oidToHex(&oid)
            return GitCommitSummary(
                oid: hex,
                shortOID: String(hex.prefix(7)),
                message: fullMessage.components(separatedBy: .newlines).first ?? fullMessage,
                authorName: author?.pointee.name.map { String(cString: $0) } ?? "",
                authorEmail: author?.pointee.email.map { String(cString: $0) } ?? "",
                authoredDate: Self.dateFromSignature(author)
            )
        }.value
    }
}

// MARK: - Local edits to files the incoming commits stop tracking (issue #137)

/// A local edit set aside during a fast-forward. `data` is nil when the edit
/// was a deletion.
struct IncomingUntrackCarry: Sendable, Equatable {
    let path: String
    let data: Data?
}

extension LocalGitService {
    /// Local changes to paths that the commits between `localOID` and
    /// `remoteOID` delete and that the incoming root `.gitignore` ignores.
    /// Another device stopped tracking those files; the edits never need a
    /// commit, so they must not block the pull or turn into a modify/delete
    /// conflict.
    fileprivate static func incomingUntrackedPaths(
        repo: OpaquePointer?,
        entries: [GitStatusEntry],
        localOID: UnsafePointer<git_oid>,
        remoteOID: UnsafePointer<git_oid>
    ) throws -> Set<String> {
        let editKinds: Set<GitFileStatusKind> = [.modified, .deleted, .typeChanged]
        let candidates = entries.filter { entry in
            guard entry.oldPath == nil, !entry.isConflicted else { return false }
            let kinds = [entry.indexStatus, entry.workTreeStatus].compactMap { $0 }
            return !kinds.isEmpty && kinds.allSatisfy(editKinds.contains)
        }.map(\.path)
        guard !candidates.isEmpty else { return [] }

        func tree(_ oid: UnsafePointer<git_oid>) throws -> OpaquePointer? {
            var oidCopy = oid.pointee
            var commit: OpaquePointer?
            defer { if let commit { git_commit_free(commit) } }
            try git2Check(git_commit_lookup(&commit, repo, &oidCopy), context: "Lookup commit")
            var tree: OpaquePointer?
            try git2Check(git_commit_tree(&tree, commit), context: "Lookup tree")
            return tree
        }
        let localTree = try tree(localOID)
        defer { if let localTree { git_tree_free(localTree) } }
        let remoteTree = try tree(remoteOID)
        defer { if let remoteTree { git_tree_free(remoteTree) } }

        func contains(_ tree: OpaquePointer?, _ path: String) -> Bool {
            var entry: OpaquePointer?
            defer { if let entry { git_tree_entry_free(entry) } }
            return git_tree_entry_bypath(&entry, tree, path) == 0
        }

        // The incoming root .gitignore decides; without one nothing is ignored.
        var ignoreEntry: OpaquePointer?
        defer { if let ignoreEntry { git_tree_entry_free(ignoreEntry) } }
        guard git_tree_entry_bypath(&ignoreEntry, remoteTree, ".gitignore") == 0,
              let blobOID = git_tree_entry_id(ignoreEntry) else { return [] }
        var blob: OpaquePointer?
        defer { if let blob { git_blob_free(blob) } }
        try git2Check(git_blob_lookup(&blob, repo, blobOID), context: "Read incoming .gitignore")
        let size = Int(git_blob_rawsize(blob))
        guard size > 0, let raw = git_blob_rawcontent(blob) else { return [] }
        let incomingRules = String(decoding: Data(bytes: raw, count: size), as: UTF8.self)

        let deleted = candidates.filter { contains(localTree, $0) && !contains(remoteTree, $0) }
        guard !deleted.isEmpty, let workdir = git_repository_workdir(repo) else { return [] }

        // A separate handle so the in-memory rules never leak into the
        // caller's repository object.
        var rulesRepo: OpaquePointer?
        defer { if let rulesRepo { git_repository_free(rulesRepo) } }
        try git2Check(git_repository_open(&rulesRepo, workdir), context: "Open repo for ignore rules")
        try git2Check(git_ignore_add_rule(rulesRepo, incomingRules), context: "Load incoming .gitignore")

        var result = Set<String>()
        for path in deleted {
            var ignored: Int32 = 0
            try git2Check(git_ignore_path_is_ignored(&ignored, rulesRepo, path), context: "Check ignore rules")
            if ignored == 1 { result.insert(path) }
        }
        return result
    }

    /// Whether any local change other than an edit to a file the incoming
    /// commits stop tracking is present.
    fileprivate static func hasBlockingLocalChanges(
        repo: OpaquePointer?,
        localOID: UnsafePointer<git_oid>,
        remoteOID: UnsafePointer<git_oid>,
        cancellationSignal: LocalGitCancellationSignal
    ) throws -> Bool {
        let entries = try statusEntries(repo: repo, cancellationSignal: cancellationSignal)
        guard !entries.isEmpty else { return false }
        let carried = try incomingUntrackedPaths(repo: repo, entries: entries, localOID: localOID, remoteOID: remoteOID)
        return entries.contains { !carried.contains($0.path) }
    }

    /// Saves and resets local edits to files the incoming fast-forward stops
    /// tracking, but only when those are the only local changes. Returns what
    /// it set aside; `restoreIncomingUntrackedChanges` puts it back.
    func setAsideIncomingUntrackedChanges(branch: String) async throws -> [IncomingUntrackCarry] {
        let path = self.localURL.path
        let root = self.localURL
        let cancellationSignal = LocalGitCancellationSignal()
        let task = Task.detached { () throws -> [IncomingUntrackCarry] in
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, path), context: "Open repo")
            Self.setPrecomposeUnicode(repo: repo)
            guard git_repository_head_detached(repo) != 1 else { return [] }

            var head: OpaquePointer?
            defer { if let head { git_reference_free(head) } }
            try git2Check(git_repository_head(&head, repo), context: "Read HEAD")
            var remoteRef: OpaquePointer?
            defer { if let remoteRef { git_reference_free(remoteRef) } }
            guard git_reference_lookup(&remoteRef, repo, "refs/remotes/origin/\(branch)") == 0,
                  let localOID = git_reference_target(head),
                  let remoteOID = git_reference_target(remoteRef),
                  git_oid_equal(localOID, remoteOID) == 0 else { return [] }
            var ahead = 0
            var behind = 0
            guard git_graph_ahead_behind(&ahead, &behind, repo, localOID, remoteOID) == 0,
                  ahead == 0, behind > 0 else { return [] }

            let entries = try Self.statusEntries(repo: repo, cancellationSignal: cancellationSignal)
            guard !entries.isEmpty else { return [] }
            let carriedPaths = try Self.incomingUntrackedPaths(
                repo: repo, entries: entries, localOID: localOID, remoteOID: remoteOID
            )
            // Any other change blocks the pull as before; touch nothing.
            guard !carriedPaths.isEmpty,
                  entries.allSatisfy({ carriedPaths.contains($0.path) }) else { return [] }

            let paths = carriedPaths.sorted()
            let carried = paths.map { relative in
                IncomingUntrackCarry(path: relative, data: try? Data(contentsOf: root.appendingPathComponent(relative)))
            }

            let cStrings = paths.map { strdup($0)! }
            let storage = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: cStrings.count)
            defer {
                for cString in cStrings { free(cString) }
                storage.deallocate()
            }
            for (index, cString) in cStrings.enumerated() { storage.advanced(by: index).pointee = cString }
            var pathspec = git_strarray(strings: storage, count: cStrings.count)

            do {
                // Index and working tree back to HEAD for just these paths.
                var headObject: OpaquePointer?
                defer { if let headObject { git_object_free(headObject) } }
                try git2Check(git_object_lookup(&headObject, repo, localOID, GIT_OBJECT_COMMIT), context: "Lookup HEAD")
                try git2Check(git_reset_default(repo, headObject, &pathspec), context: "Reset carried paths")
                var options = git_checkout_options()
                git_checkout_options_init(&options, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
                options.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue | GIT_CHECKOUT_DISABLE_PATHSPEC_MATCH.rawValue
                options.paths = pathspec
                try git2Check(git_checkout_head(repo, &options), context: "Check out carried paths")
            } catch {
                Self.restoreIncomingUntrackedChanges(carried, root: root)
                throw error
            }
            return carried
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            cancellationSignal.cancel()
        }
    }

    /// Writes set-aside edits back (or re-deletes files that were deleted).
    nonisolated static func restoreIncomingUntrackedChanges(_ carried: [IncomingUntrackCarry], root: URL) {
        let fm = FileManager.default
        for item in carried {
            let url = root.appendingPathComponent(item.path)
            if let data = item.data {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            } else if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

// MARK: - Stop tracking one path

extension LocalGitService {
    /// Index paths (tracked or staged) that `target` would stop tracking.
    func trackedPaths(matching target: GitUntrackTarget) async throws -> [String] {
        try target.validate()
        let repoPath = self.localURL.path
        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")
            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            return Self.untrackIndexPaths(index).filter(target.matches).sorted()
        }.value
    }

    /// `git rm --cached` for `target`, plus a root `.gitignore` entry, committed
    /// together so the next push stops tracking it on every device. Files stay
    /// on disk. Only the removal and `.gitignore` go into the commit: anything
    /// else that is staged stays staged. The working `.gitignore` is committed
    /// as it is on disk, so its uncommitted rules go along.
    func stopTracking(
        _ target: GitUntrackTarget,
        authorName: String,
        authorEmail: String
    ) async throws -> GitUntrackResult {
        try target.validate()
        let repoPath = self.localURL.path
        let ignoreURL = self.localURL.appendingPathComponent(GitIgnoreFile.name)

        return try await Task.detached {
            var repo: OpaquePointer?
            defer { if let repo { git_repository_free(repo) } }
            try git2Check(git_repository_open(&repo, repoPath), context: "Open repo")

            var index: OpaquePointer?
            defer { if let index { git_index_free(index) } }
            try git2Check(git_repository_index(&index, repo), context: "Get index")
            try Self.ensureNoActiveConflict(repo: repo, index: index)
            let baselineIndexChecksum = try Self.indexChecksumHex(index)

            // HEAD (absent on an unborn branch).
            var headRef: OpaquePointer?
            defer { if let headRef { git_reference_free(headRef) } }
            var headCommit: OpaquePointer?
            defer { if let headCommit { git_commit_free(headCommit) } }
            var headTree: OpaquePointer?
            defer { if let headTree { git_tree_free(headTree) } }
            let headCode = git_repository_head(&headRef, repo)
            if headCode == 0 {
                guard let headOid = git_reference_target(headRef) else {
                    throw LocalGitError.repositoryCorrupted(String(localized: "Could not resolve HEAD for commit"))
                }
                var oid = headOid.pointee
                try git2Check(git_commit_lookup(&headCommit, repo, &oid), context: "Lookup HEAD commit")
                try git2Check(git_commit_tree(&headTree, headCommit), context: "Lookup HEAD tree")
            } else if headCode != GIT_EUNBORNBRANCH.rawValue && headCode != GIT_ENOTFOUND.rawValue {
                try git2Check(headCode, context: "Read HEAD")
            }

            // The commit is built from HEAD's tree, not the shared index, so
            // unrelated staged changes stay out of it.
            var commitIndex: OpaquePointer?
            defer { if let commitIndex { git_index_free(commitIndex) } }
            try git2Check(git_index_new(&commitIndex), context: "Create stop-tracking index")
            if let headTree {
                try git2Check(git_index_read_tree(commitIndex, headTree), context: "Read HEAD tree")
            }

            let removed = Set(Self.untrackIndexPaths(index).filter(target.matches))
                .union(Self.untrackIndexPaths(commitIndex).filter(target.matches))
                .sorted()

            // Does `.gitignore` (or any other ignore rule) already cover it?
            let originalIgnore: String? = FileManager.default.fileExists(atPath: ignoreURL.path)
                ? try String(contentsOf: ignoreURL, encoding: .utf8)
                : nil
            let entry = target.ignoreEntry
            var covered = GitIgnoreFile.contains(entry, in: originalIgnore ?? "")
            if !covered {
                let probes: [String]
                switch target {
                case .file: probes = [target.path]
                case .folder: probes = [target.path + "/"]
                case .pattern: probes = removed
                }
                covered = try !probes.isEmpty && probes.allSatisfy { probe in
                    var ignored: Int32 = 0
                    try git2Check(git_ignore_path_is_ignored(&ignored, repo, probe), context: "Check ignore rules")
                    return ignored == 1
                }
            }
            guard !removed.isEmpty || !covered else {
                throw GitUntrackError.notTracked(target.displayName)
            }

            let indexLock = try Self.lockUnchangedIndex(
                repo: repo,
                index: index,
                baselineChecksum: baselineIndexChecksum
            )
            defer { indexLock.release() }

            var wroteIgnore = false
            var committed = false
            do {
                if !covered {
                    try GitIgnoreFile.appending(entry, to: originalIgnore ?? "")
                        .write(to: ignoreURL, atomically: true, encoding: .utf8)
                    wroteIgnore = true
                }

                for path in removed {
                    for target in [index, commitIndex] {
                        let code = path.withCString { git_index_remove_bypath(target, $0) }
                        if code != 0 && code != GIT_ENOTFOUND.rawValue {
                            try git2Check(code, context: "Stop tracking \(path)")
                        }
                    }
                }
                if FileManager.default.fileExists(atPath: ignoreURL.path) {
                    try git2Check(git_index_add_bypath(index, GitIgnoreFile.name), context: "Stage .gitignore")
                    guard let ignoreEntry = git_index_get_bypath(index, GitIgnoreFile.name, 0) else {
                        throw LocalGitError.repositoryCorrupted(String(localized: "Could not read the Git index."))
                    }
                    try git2Check(git_index_add(commitIndex, ignoreEntry), context: "Add .gitignore to commit")
                }

                try indexLock.prepare(index: index)

                var treeOid = git_oid()
                try git2Check(git_index_write_tree_to(&treeOid, commitIndex, repo), context: "Write tree")
                var commitSHA: String?
                let unchanged = headTree.map { git_oid_equal(git_tree_id($0), &treeOid) == 1 } ?? false
                if !unchanged {
                    var tree: OpaquePointer?
                    defer { if let tree { git_tree_free(tree) } }
                    try git2Check(git_tree_lookup(&tree, repo, &treeOid), context: "Lookup tree")
                    var sig: UnsafeMutablePointer<git_signature>?
                    defer { if let sig { git_signature_free(sig) } }
                    try createGitSignature(&sig, authorName: authorName, authorEmail: authorEmail)
                    var commitOid = git_oid()
                    var parents: [OpaquePointer?] = headCommit.map { [$0] } ?? []
                    try parents.withUnsafeMutableBufferPointer { buffer in
                        try git2Check(
                            git_commit_create(
                                &commitOid, repo, "HEAD", sig, sig, nil,
                                target.commitMessage, tree,
                                buffer.count, buffer.count == 0 ? nil : buffer.baseAddress
                            ),
                            context: "Create stop-tracking commit"
                        )
                    }
                    commitSHA = oidToHex(&commitOid)
                    committed = true
                }

                try indexLock.commitPreparedIndex()
                return GitUntrackResult(
                    removedPaths: removed,
                    addedIgnoreEntry: covered ? nil : entry,
                    commitSHA: commitSHA
                )
            } catch {
                // Once the commit exists the new rule belongs to it; keep it.
                if wroteIgnore, !committed {
                    if let originalIgnore {
                        try? originalIgnore.write(to: ignoreURL, atomically: true, encoding: .utf8)
                    } else {
                        try? FileManager.default.removeItem(at: ignoreURL)
                    }
                }
                throw error
            }
        }.value
    }

    private static func untrackIndexPaths(_ index: OpaquePointer?) -> [String] {
        (0..<git_index_entrycount(index)).compactMap { position in
            git_index_get_byindex(index, position).map { String(cString: $0.pointee.path) }
        }
    }
}
