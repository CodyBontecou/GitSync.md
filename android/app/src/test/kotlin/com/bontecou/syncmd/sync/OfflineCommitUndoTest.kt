package com.bontecou.syncmd.sync

import android.content.SharedPreferences
import com.bontecou.syncmd.data.models.Commit
import com.bontecou.syncmd.data.models.RevertResult
import com.bontecou.syncmd.data.models.RevertStrategy
import com.bontecou.syncmd.services.git.HistoryService
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.test.runTest
import org.junit.Test
import org.mockito.kotlin.any
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.doAnswer
import org.mockito.kotlin.eq
import org.mockito.kotlin.mock
import org.mockito.kotlin.never
import org.mockito.kotlin.verify
import org.mockito.kotlin.whenever

class OfflineCommitUndoTest {
    private fun queue(): OfflineQueue {
        val store = mutableMapOf<String, String>()
        val editor = mock<SharedPreferences.Editor>()
        whenever(editor.putString(any(), anyOrNull())).doAnswer { store[it.getArgument(0)] = it.getArgument(1); editor }
        val prefs = mock<SharedPreferences>()
        whenever(prefs.edit()).thenReturn(editor)
        whenever(prefs.getString(any(), anyOrNull())).doAnswer { store[it.getArgument(0)] }
        return OfflineQueue(prefs)
    }

    private suspend fun history(head: String): HistoryService {
        val history = mock<HistoryService>()
        whenever(history.getLatestCommit("/v")).thenReturn(Result.success(Commit(head, author = "a", message = "m", parentHashes = listOf("p1"))))
        whenever(history.revertCommit(eq("/v"), any(), any())).thenReturn(Result.success(RevertResult(true, "p1", "Soft reset")))
        return history
    }

    @Test fun resetsTheCommitAndDropsItsOwnPushEntry() = runTest {
        val queue = queue().also { it.enqueue("/v", QueuedOp.PUSH) }
        val history = history("c1")
        assertThat(OfflineCommitUndo(history, queue).undo("/v", UndoCommit("c1", "p1", clearsQueue = true)).isSuccess).isTrue()
        verify(history).revertCommit("/v", "p1", RevertStrategy.SOFT_RESET)
        assertThat(queue.get("/v")).isNull()
    }

    @Test fun keepsAnEntryThatWasAlreadyThereOrIsNowSync() = runTest {
        val earlier = queue().also { it.enqueue("/v", QueuedOp.PULL); it.enqueue("/v", QueuedOp.PUSH) }  // SYNC
        OfflineCommitUndo(history("c1"), earlier).undo("/v", UndoCommit("c1", "p1", clearsQueue = false))
        assertThat(earlier.get("/v")).isEqualTo(QueuedOp.SYNC)
        val sync = queue().also { it.enqueue("/v", QueuedOp.PULL); it.enqueue("/v", QueuedOp.PUSH) }
        OfflineCommitUndo(history("c1"), sync).undo("/v", UndoCommit("c1", "p1", clearsQueue = true))
        assertThat(sync.get("/v")).isEqualTo(QueuedOp.SYNC)
    }

    @Test fun refusesWhenTheVaultMovedOn() = runTest {
        val queue = queue().also { it.enqueue("/v", QueuedOp.PUSH) }
        val history = history("c2")
        assertThat(OfflineCommitUndo(history, queue).undo("/v", UndoCommit("c1", "p1", true)).isFailure).isTrue()
        verify(history, never()).revertCommit(any(), any(), any())
        assertThat(queue.get("/v")).isEqualTo(QueuedOp.PUSH)
    }
}
