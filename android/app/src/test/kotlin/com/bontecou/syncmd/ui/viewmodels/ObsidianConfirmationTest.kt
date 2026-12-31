package com.bontecou.syncmd.ui.viewmodels

import androidx.lifecycle.ViewModelStore
import com.bontecou.syncmd.automation.PullAllCatalog
import com.bontecou.syncmd.obsidian.ObsidianConnections
import com.bontecou.syncmd.obsidian.ObsidianIncoming
import kotlinx.coroutines.*
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.*
import org.junit.Assert.*
import org.mockito.kotlin.*
import java.util.UUID

/** An incoming syncmd://obsidian link only queues a request; nothing is written until the user approves. */
@OptIn(ExperimentalCoroutinesApi::class)
class ObsidianConfirmationTest {
    private lateinit var connections: ObsidianConnections
    private lateinit var model: ObsidianViewModel
    private val delivered = mutableListOf<String>()
    private val preview = ObsidianConnections.Preview("Notes", "notes", "octocat", "abc")
    private fun link(path: String = "connect", repo: String = UUID.randomUUID().toString()) =
        ObsidianIncoming.parse("syncmd://obsidian/$path?repoID=$repo&vault=Notes" + if (path == "connect") "&requestID=${UUID.randomUUID()}" else "")

    @Before fun setup() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        connections = mock()
        whenever(connections.catalog).thenReturn(mock<PullAllCatalog>())
        whenever(connections.preview(any())).thenReturn(preview)
        runBlocking { whenever(connections.handle(any(), anyOrNull(), any())).thenReturn("obsidian://gitsync-connect?vault=Notes&requestID=x&status=ready") }
        model = ObsidianViewModel(connections) { delivered += it }
        awaitIdle() // the view model's initial reload runs on IO; approve() is ignored while it is busy
    }
    private fun awaitIdle() {
        val deadline = System.nanoTime() + 5_000_000_000L
        while (model.state.value.busy && System.nanoTime() < deadline) Thread.sleep(5)
        assertFalse("view model still busy", model.state.value.busy)
    }
    @After fun cleanup() { ViewModelStore().apply { put("obsidian", model); clear() }; Dispatchers.resetMain() }

    @Test fun offeringALinkDoesNotHandleIt() {
        val incoming = link(); model.offer(incoming)
        assertEquals(incoming, model.state.value.pending)
        runBlocking { verify(connections, never()).handle(any(), anyOrNull(), any()) }
        assertTrue(delivered.isEmpty())
    }
    @Test fun cancelAndStopDropTheRequestWithoutHandling() {
        model.offer(link()); model.cancel()
        assertNull(model.state.value.pending); model.approve()
        model.offer(link("prepare")); model.stop(); model.approve()
        assertNull(model.state.value.pending)
        runBlocking { verify(connections, never()).handle(any(), anyOrNull(), any()) }
        assertTrue(delivered.isEmpty())
    }
    @Test fun approveHandlesOnceWithTheRecipientSeenWhenShown() {
        val incoming = link(); model.offer(incoming); model.approve(); awaitIdle()
        runBlocking { verify(connections).handle(eq(incoming), eq("abc"), eq(true)) }
        assertNull(model.state.value.pending)
    }
    @Test fun aSecondLinkCannotReplaceThePendingOne() {
        val first = link(); model.offer(first); model.offer(link())
        assertEquals(first, model.state.value.pending)
        model.approve(); awaitIdle()
        runBlocking { verify(connections).handle(eq(first), anyOrNull(), any()) }
    }
    @Test fun unknownConnectionCannotBeApproved() {
        doThrow(IllegalStateException("Unknown connection")).whenever(connections).preview(any())
        model.offer(link()); model.approve()
        runBlocking { verify(connections, never()).handle(any(), anyOrNull(), any()) }
    }
}
