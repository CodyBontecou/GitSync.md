package com.bontecou.syncmd.sync

import android.content.SharedPreferences
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Test
import org.mockito.kotlin.any
import org.mockito.kotlin.anyOrNull
import org.mockito.kotlin.doAnswer
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever

@OptIn(ExperimentalCoroutinesApi::class)
class OfflineQueueTest {
    private fun prefs(store: MutableMap<String, String> = mutableMapOf()): SharedPreferences {
        val editor = mock<SharedPreferences.Editor>()
        whenever(editor.putString(any(), anyOrNull())).doAnswer { store[it.getArgument(0)] = it.getArgument(1); editor }
        val prefs = mock<SharedPreferences>()
        whenever(prefs.edit()).thenReturn(editor)
        whenever(prefs.getString(any(), anyOrNull())).doAnswer { store[it.getArgument(0)] }
        return prefs
    }

    @Test fun sameOperationStaysAndDifferentOnesBecomeSync() {
        val queue = OfflineQueue(prefs())
        assertThat(queue.enqueue("/a", QueuedOp.PUSH)).isEqualTo(QueuedOp.PUSH)
        assertThat(queue.enqueue("/a", QueuedOp.PUSH)).isEqualTo(QueuedOp.PUSH)
        assertThat(queue.enqueue("/a", QueuedOp.PULL)).isEqualTo(QueuedOp.SYNC)
        assertThat(queue.enqueue("/a", QueuedOp.PUSH)).isEqualTo(QueuedOp.SYNC)
        assertThat(queue.enqueue("/b", QueuedOp.PULL)).isEqualTo(QueuedOp.PULL)
    }

    @Test fun persistsInOrderAndClears() {
        val store = mutableMapOf<String, String>()
        val queue = OfflineQueue(prefs(store))
        queue.enqueue("/vaults/b c=d", QueuedOp.PULL)
        queue.enqueue("/vaults/a", QueuedOp.PUSH)
        val reloaded = OfflineQueue(prefs(store))
        assertThat(reloaded.snapshot().entries.map { it.key to it.value })
            .containsExactly("/vaults/b c=d" to QueuedOp.PULL, "/vaults/a" to QueuedOp.PUSH).inOrder()
        reloaded.clear("/vaults/b c=d")
        assertThat(OfflineQueue(prefs(store)).snapshot()).containsExactly("/vaults/a", QueuedOp.PUSH)
    }

    @Test fun replayRunsInOrderDropsRemovedVaultsAndStopsWhenOffline() = runTest {
        val queue = OfflineQueue(prefs())
        listOf("/a", "/gone", "/b", "/c").forEach { queue.enqueue(it, QueuedOp.PUSH) }
        var online = true
        val ran = mutableListOf<String>()
        val replay = OfflineReplay(queue, { online }, { it != "/gone" }, { path, _ -> ran += path; queue.clear(path); if (path == "/b") online = false })
        replay.replayAll()
        assertThat(ran).containsExactly("/a", "/b").inOrder()
        assertThat(queue.snapshot().keys).containsExactly("/c")
    }

    @Test fun replaysTwoSecondsAfterTheConnectionReturns() = runTest(StandardTestDispatcher()) {
        val queue = OfflineQueue(prefs())
        queue.enqueue("/a", QueuedOp.SYNC)
        val online = MutableStateFlow(false)
        val ran = mutableListOf<Pair<String, QueuedOp>>()
        val replay = OfflineReplay(queue, { online.value }, { true }, { p, op -> ran += p to op }, settle = 2_000)
        replay.watch(TestScope(testScheduler), online)
        runCurrent()
        online.value = true
        runCurrent()
        advanceTimeBy(1_999); runCurrent()
        assertThat(ran).isEmpty()
        advanceTimeBy(2); runCurrent()
        assertThat(ran).containsExactly("/a" to QueuedOp.SYNC)
    }
}
