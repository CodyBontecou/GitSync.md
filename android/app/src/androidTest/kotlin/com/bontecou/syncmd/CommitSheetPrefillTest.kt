package com.bontecou.syncmd

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.lifecycle.ViewModelStore
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.data.models.UnifiedDiffResult
import com.bontecou.syncmd.domain.repository.DiffRepository
import com.bontecou.syncmd.services.git.*
import com.bontecou.syncmd.services.github.GitHubAuthManager
import com.bontecou.syncmd.ui.components.CommitSheet
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.BranchViewModel
import com.bontecou.syncmd.ui.viewmodels.DiffViewModel
import kotlinx.coroutines.CompletableDeferred
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.api.ResetCommand
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.UUID

/** Issue #659: the commit sheet prefills its suggestion even when that settled while changes were loading. */
class CommitSheetPrefillTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private lateinit var workspace: File
    private lateinit var root: File
    private val store = ViewModelStore()
    @Volatile private var gate: CompletableDeferred<Unit>? = null
    private lateinit var diffVM: DiffViewModel
    private lateinit var branchVM: BranchViewModel

    @Before fun setup() {
        workspace = File(context.filesDir, "commit-prefill-${UUID.randomUUID()}")
        root = SampleRepository.openOrCreate(workspace)
        Git.open(root).use { git ->
            git.reset().setMode(ResetCommand.ResetType.HARD).call()
            File(root, "notes.md").writeText("Staged edit\n")
            git.add().addFilepattern("notes.md").call()
            File(root, "other.md").writeText("Left out\n")
        }
        val local = LocalDiffRepository()
        val gated = object : DiffRepository by local {
            override suspend fun getDiff(repoPath: String): Result<UnifiedDiffResult> { gate?.await(); return local.getDiff(repoPath) }
        }
        compose.runOnUiThread {
            val branches = BranchService(LocalBranchRepository())
            diffVM = DiffViewModel(DiffService(gated), PushService(LocalRemoteRepository(), LocalBranchRepository(), LocalHistoryRepository()), branches,
                com.bontecou.syncmd.security.RepositoryAuthors(GitHubAuthManager(context), com.bontecou.syncmd.security.RepositoryCredentialStore(context)))
            branchVM = BranchViewModel(branches)
            store.put("diff", diffVM); store.put("branch", branchVM)
            diffVM.setRepositoryPath(root.path)
        }
        compose.waitUntil(10_000) { !diffVM.isLoading.value && diffVM.diff.value != null }
    }
    @After fun cleanup() {
        gate?.complete(Unit)
        compose.runOnUiThread { store.clear() }
        workspace.deleteRecursively()
    }

    private fun openSheetDuringLoad() {
        // The diff (and so the suggestion) is known, and a reload is still running when the sheet opens.
        gate = CompletableDeferred()
        compose.runOnUiThread { diffVM.loadDiff() }
        compose.setContent { SyncMdTheme {
            if (!dismissed.value) CommitSheet(root.path, "Notes", onDismiss = { dismissed.value = true }, diffVM = diffVM, branchVM = branchVM)
        } }
        compose.onNodeWithTag("commit-sheet-message").assertExists()
        compose.waitForIdle()
        assertTrue(diffVM.isLoading.value)
        assertEquals("", diffVM.commitMessage.value)
    }
    private val dismissed = androidx.compose.runtime.mutableStateOf(false)
    private fun finishLoad() {
        gate!!.complete(Unit)
        compose.waitUntil(10_000) { !diffVM.isLoading.value }
        compose.waitForIdle()
    }

    @Test fun suggestionFoundDuringALoadIsFilledInWhenTheLoadEnds() {
        openSheetDuringLoad()
        finishLoad()
        assertTrue("No message was filled in", diffVM.commitMessage.value.isNotBlank())
        compose.onNodeWithTag("commit-sheet-local").assertIsEnabled()
    }

    @Test fun aMessageAlreadyTypedIsKeptWhenTheLoadEnds() {
        openSheetDuringLoad()
        compose.runOnUiThread { diffVM.setCommitMessage("My own words") }
        finishLoad()
        assertEquals("My own words", diffVM.commitMessage.value)
    }

    @Test fun committingClosesTheSheetWithoutLeavingAMessageBehind() {
        openSheetDuringLoad()
        finishLoad()
        compose.onNodeWithTag("commit-sheet-local").performClick()
        compose.waitUntil(10_000) { dismissed.value }
        compose.waitForIdle()
        assertNull(diffVM.errorMessage.value)
        assertEquals("", diffVM.commitMessage.value)
    }
}
