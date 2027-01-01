package com.bontecou.syncmd

import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModelStore
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.data.models.CommitFileChange
import com.bontecou.syncmd.domain.repository.HistoryRepository
import com.bontecou.syncmd.services.git.*
import com.bontecou.syncmd.ui.screens.HistoryScreen
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.HistoryViewModel
import kotlinx.coroutines.CompletableDeferred
import org.junit.*
import org.junit.Assert.*
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

/** Issue #573: expanding a commit in History lists the files it changed. */
class CommitFilesScreenTest {
    @get:Rule val compose = createComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private lateinit var workspace: File
    private lateinit var vault: File
    private lateinit var model: HistoryViewModel
    private val requested = CopyOnWriteArrayList<String>()
    private var reading: suspend (suspend () -> Result<List<CommitFileChange>>) -> Result<List<CommitFileChange>> = { it() }

    @Before fun setup() {
        workspace = File(instrumentation.targetContext.filesDir, "commit-files-${UUID.randomUUID()}")
        vault = SampleRepository.openOrCreate(workspace)
        SampleQaFixtures.commitFileChanges(vault)
        val local = LocalHistoryRepository()
        val repository = object : HistoryRepository by local {
            override suspend fun getCommitFiles(repoPath: String, commitHash: String): Result<List<CommitFileChange>> {
                requested += commitHash
                return reading { local.getCommitFiles(repoPath, commitHash) }
            }
        }
        model = HistoryViewModel(HistoryService(repository), PushService(LocalRemoteRepository(), LocalBranchRepository(), repository))
    }
    @After fun cleanup() {
        instrumentation.runOnMainSync { ViewModelStore().apply { put("history", model); clear() } }
        workspace.deleteRecursively()
    }
    private fun show() {
        compose.setContent { SyncMdTheme { HistoryScreen(vault.path, "Sample", {}, showNavigation = false, viewModel = model, syncViewModel = null) } }
        compose.waitUntil(10_000) { compose.onAllNodesWithText("Reorganise notes").fetchSemanticsNodes().isNotEmpty() }
    }
    private fun awaitTag(tag: String) = compose.waitUntil(10_000) { compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() }
    private fun row(name: String) = compose.onNode(hasTestTag("commit-file") and hasText(name))

    @Test fun expandingLoadsAndListsEachFileWithASpokenBadge() {
        show()
        assertTrue(requested.isEmpty())
        compose.onNodeWithText("Reorganise notes").performClick()
        awaitTag("commit-files-count")
        compose.onNodeWithTag("commit-files-count").assertTextEquals("4 files changed")
        row("README.md").assert(hasContentDescription("Modified")).assert(hasText("/"))
        row("café-日記.md").assert(hasContentDescription("Added")).assert(hasText("ideas/"))
        row("old-inbox.md").assert(hasContentDescription("Deleted"))
        row("plan.md").assert(hasContentDescription("Renamed")).assert(hasText("projects/")).assert(hasText("from ideas/draft.md"))
        // Closing and opening again uses the list already read.
        compose.onNodeWithText("Reorganise notes").performClick()
        compose.onAllNodesWithTag("commit-file").assertCountEquals(0)
        compose.onNodeWithText("Reorganise notes").performClick()
        awaitTag("commit-file")
        assertEquals(1, requested.size)
    }

    @Test fun aLargeCommitScrollsWithoutComposingEveryRow() {
        show()
        compose.onNodeWithText("Import 400 notes").performClick()
        awaitTag("commit-file")
        compose.onNodeWithTag("commit-files-count").assertTextEquals("400 files changed")
        assertTrue(compose.onAllNodesWithTag("commit-file").fetchSemanticsNodes().size < 60)
        compose.onNodeWithTag("history-ready").performScrollToNode(hasText("note-400.md"))
        row("note-400.md").assertIsDisplayed()
    }

    @Test fun loadingThenFailureOffersRetry() {
        val release = CompletableDeferred<Unit>()
        reading = { release.await(); Result.failure(IOException("Owned read failure")) }
        show()
        compose.onNodeWithText("Reorganise notes").performClick()
        awaitTag("commit-files-loading")
        reading = { it() }
        release.complete(Unit)
        awaitTag("commit-files-failed")
        compose.onNodeWithTag("commit-files-retry").performClick()
        awaitTag("commit-files-count")
        assertEquals(2, requested.size)
    }
}
