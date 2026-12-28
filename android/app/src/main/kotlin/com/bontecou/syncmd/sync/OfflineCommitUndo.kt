package com.bontecou.syncmd.sync

import com.bontecou.syncmd.R
import com.bontecou.syncmd.data.models.DirtyRepoException
import com.bontecou.syncmd.data.models.RevertStrategy
import com.bontecou.syncmd.services.git.HistoryService
import com.bontecou.syncmd.services.git.UndoRefusal
import com.bontecou.syncmd.services.git.UndoRefusedException
import com.bontecou.syncmd.ui.util.UiTextFailure

/**
 * What Undo needs after "Committed · syncs when online": the commit it made, its parent, and whether the
 * vault's PUSH queue entry came only from that commit (an earlier PULL, SYNC or PUSH entry stays).
 */
data class UndoCommit(val sha: String, val parent: String, val clearsQueue: Boolean, val pushed: Boolean = false)

/** Undo for an offline commit: reset the local commit (keeping its changes staged) and drop its queue entry. */
class OfflineCommitUndo(private val history: HistoryService, private val queue: OfflineQueue,
    /** When set, the reset runs through its guards (HEAD unchanged, not on the remote) under the repository lease. */
    private val unpushed: com.bontecou.syncmd.services.git.UnpushedCommitUndo? = null) {
    suspend fun undo(path: String, undo: UndoCommit): Result<Unit> {
        if (unpushed != null) {
            unpushed.undo(path, undo.sha).getOrElse { return Result.failure(it.undoFailure()) }
            if (undo.clearsQueue && queue.get(path) == QueuedOp.PUSH) queue.clear(path)
            return Result.success(Unit)
        }
        val head = history.getLatestCommit(path).getOrElse { return Result.failure(it) }
        // Newer commits would be lost by a reset to the parent: only undo the commit that was just made.
        if (head.hash != undo.sha) return Result.failure(IllegalStateException("The vault has moved on since this commit"))
        history.revertCommit(path, undo.parent, RevertStrategy.SOFT_RESET).getOrElse { return Result.failure(it) }
        if (undo.clearsQueue && queue.get(path) == QueuedOp.PUSH) queue.clear(path)
        return Result.success(Unit)
    }
}

/**
 * Undo for a single pushed commit: revert it, then publish the revert. Only a clean revert (the commit
 * was created and nothing conflicted) is pushed; a conflicting revert is reported and nothing is pushed.
 */
class PushedCommitUndo(private val history: HistoryService, private val push: suspend () -> VaultSyncResult) {
    /** The revert's push result: only a [VaultSyncResult.Done] that is not queued means it was published. */
    suspend fun undo(path: String, sha: String): Result<VaultSyncResult> {
        val revert = history.revertCommit(path, sha, RevertStrategy.CREATE_NEW_COMMIT).getOrElse { return Result.failure(it.undoFailure()) }
        if (!revert.success || revert.conflictsDetected > 0 || revert.newCommitHash == null) {
            return Result.failure(UiTextFailure(if (revert.conflictsDetected > 0) R.string.push_undo_error_conflicts else R.string.gitops_action_failed))
        }
        return runCatching { push() }
    }
}

/**
 * The localized reason Undo did not run. Local edits in the way are a revert error here: rethrown as they are,
 * a sync run would take them for a blocked pull and offer to commit them.
 */
private fun Throwable.undoFailure(): Throwable = when (this) {
    is UndoRefusedException -> UiTextFailure(when (reason) {
        UndoRefusal.NO_HEAD -> R.string.push_undo_error_no_head
        UndoRefusal.MOVED -> R.string.push_undo_error_moved
        UndoRefusal.ON_REMOTE -> R.string.push_undo_error_on_remote
        UndoRefusal.SINGLE_PARENT -> R.string.push_undo_error_single_parent
    })
    is DirtyRepoException -> UiTextFailure(R.string.push_undo_error_local_changes)
    else -> this
}

/** Only a published push (not rejected, failed or queued for later) is "Push undone"; anything else is shown as it is. */
fun pushUndoOutcome(pushed: VaultSyncResult, undone: VaultSyncResult): VaultSyncResult =
    if (pushed is VaultSyncResult.Done && !pushed.queued) undone else pushed
