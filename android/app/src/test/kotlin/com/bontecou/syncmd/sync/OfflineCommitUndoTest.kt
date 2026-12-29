package com.bontecou.syncmd.sync

import android.content.SharedPreferences
import com.bontecou.syncmd.R
import com.bontecou.syncmd.data.models.Commit
import com.bontecou.syncmd.data.models.RevertResult
import com.bontecou.syncmd.data.models.RevertStrategy
import com.bontecou.syncmd.services.git.HistoryService
import com.bontecou.syncmd.services.git.UndoRefusal
import com.bontecou.syncmd.services.git.UndoRefusedException
import com.bontecou.syncmd.services.git.UnpushedCommitUndo
import com.bontecou.syncmd.ui.util.UiText
import com.bontecou.syncmd.ui.util.UiTextFailure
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

class UndoRefusalTextTest {
    @Test fun everyRefusalHasItsOwnLocalizedText() = runTest {
        val texts = UndoRefusal.entries.map { reason ->
            val unpushed = mock<UnpushedCommitUndo>()
            whenever(unpushed.undo(eq("/v"), eq("c1"), any())).thenReturn(Result.failure(UndoRefusedException(reason)))
            val failure = OfflineCommitUndo(mock(), mock(), unpushed).undo("/v", UndoCommit("c1", "p1", clearsQueue = true)).exceptionOrNull()
            (failure as UiTextFailure).text
        }
        assertThat(texts).containsExactly(UiText.res(R.string.push_undo_error_no_head), UiText.res(R.string.push_undo_error_moved),
            UiText.res(R.string.push_undo_error_on_remote), UiText.res(R.string.push_undo_error_single_parent)).inOrder()
    }
}

class PushedCommitUndoTest {
    private fun history(result: RevertResult): HistoryService = mock<HistoryService>().also {
        kotlinx.coroutines.runBlocking { whenever(it.revertCommit(eq("/v"), eq("c1"), any())).thenReturn(Result.success(result)) }
    }

    @Test fun pushesACleanRevert() = runTest {
        var pushed = 0
        val history = history(RevertResult(true, "r1", "Reverted"))
        assertThat(PushedCommitUndo(history) { pushed++; VaultSyncResult.Done(UiText.Raw("ok")) }.undo("/v", "c1").isSuccess).isTrue()
        verify(history).revertCommit("/v", "c1", RevertStrategy.CREATE_NEW_COMMIT)
        assertThat(pushed).isEqualTo(1)
    }

    @Test fun doesNotPushAConflictingRevert() = runTest {
        var pushed = 0
        val result = PushedCommitUndo(history(RevertResult(false, null, "Conflicts", conflictsDetected = 2))) { pushed++; VaultSyncResult.Done(UiText.Raw("ok")) }.undo("/v", "c1")
        assertThat(result.isFailure).isTrue()
        assertThat(pushed).isEqualTo(0)
    }
}
