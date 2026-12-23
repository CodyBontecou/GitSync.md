package com.bontecou.syncmd.sync

import com.bontecou.syncmd.data.models.RevertStrategy
import com.bontecou.syncmd.services.git.HistoryService

/**
 * What Undo needs after "Committed · syncs when online": the commit it made, its parent, and whether the
 * vault's PUSH queue entry came only from that commit (an earlier PULL, SYNC or PUSH entry stays).
 */
data class UndoCommit(val sha: String, val parent: String, val clearsQueue: Boolean)

/** Undo for an offline commit: reset the local commit (keeping its changes staged) and drop its queue entry. */
class OfflineCommitUndo(private val history: HistoryService, private val queue: OfflineQueue) {
    suspend fun undo(path: String, undo: UndoCommit): Result<Unit> {
        val head = history.getLatestCommit(path).getOrElse { return Result.failure(it) }
        // Newer commits would be lost by a reset to the parent: only undo the commit that was just made.
        if (head.hash != undo.sha) return Result.failure(IllegalStateException("The vault has moved on since this commit"))
        history.revertCommit(path, undo.parent, RevertStrategy.SOFT_RESET).getOrElse { return Result.failure(it) }
        if (undo.clearsQueue && queue.get(path) == QueuedOp.PUSH) queue.clear(path)
        return Result.success(Unit)
    }
}
