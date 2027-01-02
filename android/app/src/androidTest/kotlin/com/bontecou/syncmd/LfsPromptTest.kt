package com.bontecou.syncmd

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.ViewModelStore
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.services.git.*
import com.bontecou.syncmd.services.git.lfs.GitLfs
import com.bontecou.syncmd.services.git.lfs.LfsPointer
import com.bontecou.syncmd.services.git.lfs.LfsTracking
import com.bontecou.syncmd.services.github.GitHubAuthManager
import com.bontecou.syncmd.ui.adaptive.InlineCommitForm
import com.bontecou.syncmd.ui.components.CommitSheet
import com.bontecou.syncmd.ui.components.LocalOpenLargeFiles
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.BranchViewModel
import com.bontecou.syncmd.ui.viewmodels.DiffViewModel
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.junit.*
import org.junit.Assert.*
import java.io.File
import java.util.UUID

/** Issue #570: the commit sheet offers Git LFS for a new PDF instead of failing. */
class LfsPromptTest {
    @get:Rule val compose = createComposeRule()
    private val instrumentation get() = InstrumentationRegistry.getInstrumentation()
    private val context get() = instrumentation.targetContext
    private val rules = "*.pdf filter=lfs diff=lfs merge=lfs -text\n*.PDF filter=lfs diff=lfs merge=lfs -text\n"
    private lateinit var workspace: File
    private lateinit var root: File
    private lateinit var model: DiffViewModel
    private lateinit var branches: BranchViewModel
    private var open by mutableStateOf(true)
    private val largeFiles = mutableListOf<String>()

    /** The sample vault has one uncommitted edit, notes.md. */
    @Before fun setup() {
        workspace = File(context.filesDir, "lfs-prompt-${UUID.randomUUID()}")
        root = SampleRepository.openOrCreate(workspace)
        instrumentation.runOnMainSync {
            val branch = BranchService(LocalBranchRepository())
            model = DiffViewModel(DiffService(LocalDiffRepository()),
                PushService(LocalRemoteRepository(), LocalBranchRepository(), LocalHistoryRepository()), branch,
                com.bontecou.syncmd.security.RepositoryAuthors(GitHubAuthManager(context), com.bontecou.syncmd.security.RepositoryCredentialStore(context)))
            branches = BranchViewModel(branch)
        }
    }
    @After fun cleanup() {
        instrumentation.runOnMainSync { ViewModelStore().apply { put("diff", model); put("branch", branches); clear() } }
        workspace.deleteRecursively()
    }
    private fun pdf(vararg bytes: Byte = byteArrayOf(0, 1, 2)) = File(root, "guide.pdf").writeBytes(bytes)
    private fun show() = compose.setContent {
        SyncMdTheme {
            CompositionLocalProvider(LocalOpenLargeFiles provides { largeFiles += it }) {
                if (open) CommitSheet(root.path, "Sample", onDismiss = { open = false }, diffVM = model, branchVM = branches)
            }
        }
    }
    private fun await(tag: String) = compose.waitUntil(10_000) { compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() }
    private fun idle() = compose.waitUntil(10_000) { !model.isLoading.value }
    private fun click(tag: String) = compose.onNodeWithTag(tag).performScrollTo().performClick()
    private fun index(): Map<String, ByteArray> = GitLfs.open(root).use { git ->
        val cache = git.repository.readDirCache()
        (0 until cache.entryCount).associate { cache.getEntry(it).pathString to git.repository.open(cache.getEntry(it).objectId).bytes }
    }
    private fun staged() = Git.open(root).use { git -> git.status().call().let { it.added + it.changed } }
    private fun commits() = Git.open(root).use { it.log().call().count() }
    private fun assertCommittedAsPointer() {
        compose.waitUntil(10_000) { !open }
        assertEquals(rules, File(root, ".gitattributes").readText())
        assertNotNull(LfsPointer.parse(index().getValue("guide.pdf")))
        GitLfs.open(root).use { assertTrue(it.status().call().isClean) }
    }

    @Test fun acceptingOnOpenStagesTheFileAndItsRulesThenCommits() {
        pdf(); val before = commits(); show(); await("lfs-prompt")
        assertEquals(setOf("notes.md"), staged())
        compose.onNodeWithText("Use Git LFS?").assertIsDisplayed()
        compose.onNodeWithText("1 large or binary file should be stored with Git LFS before committing.").assertIsDisplayed()
        compose.onNodeWithTag("lfs-prompt-file:guide.pdf").assertIsDisplayed()
        compose.onNodeWithTag("lfs-prompt-use").performClick()
        compose.waitUntil(10_000) { staged() == setOf("notes.md", "guide.pdf", ".gitattributes") }; idle()
        compose.onAllNodesWithTag("lfs-prompt").assertCountEquals(0)
        compose.onNodeWithTag("commit-sheet-push-after").performScrollTo()
        compose.onNodeWithTag("commit-sheet-local").performClick()
        assertCommittedAsPointer()
        assertEquals(before + 1, commits())
    }

    @Test fun acceptingDuringACommitFinishesThatCommit() {
        pdf()
        Git.open(root).use { it.add().addFilepattern("guide.pdf").addFilepattern("notes.md").call() }
        show(); idle()
        compose.waitUntil(10_000) { model.commitMessage.value.isNotEmpty() }
        compose.onAllNodesWithTag("lfs-prompt").assertCountEquals(0)
        compose.onNodeWithTag("commit-sheet-local").performClick()
        await("lfs-prompt"); assertTrue(open); assertNull(model.errorMessage.value)
        compose.onNodeWithTag("lfs-prompt-use").performClick()
        assertCommittedAsPointer()
    }

    @Test fun notNowKeepsTheDraftAndStagedFiles() {
        pdf(); show(); await("lfs-prompt")
        instrumentation.runOnMainSync { model.setCommitMessage("My draft") }
        val before = index().keys
        compose.onNodeWithTag("lfs-prompt-not-now").performClick()
        compose.onAllNodesWithTag("lfs-prompt").assertCountEquals(0)
        assertTrue(open); assertEquals("My draft", model.commitMessage.value); assertNull(model.errorMessage.value)
        assertEquals(before, index().keys); assertEquals(setOf("notes.md"), staged())
        assertFalse(File(root, ".gitattributes").exists())
        // Ticking the file asks again.
        click("commit-sheet-file-guide.pdf"); await("lfs-prompt")
    }

    @Test fun aChangedFileIsAskedAboutAgain() {
        pdf(); show(); await("lfs-prompt")
        pdf(0, 9, 9, 9)
        compose.onNodeWithTag("lfs-prompt-use").performClick()
        await("lfs-prompt-changed")
        assertFalse(File(root, ".gitattributes").exists())
        compose.onNodeWithTag("lfs-prompt-use").performClick()
        compose.waitUntil(10_000) { "guide.pdf" in staged() }; idle()
        assertEquals(rules, File(root, ".gitattributes").readText())
    }

    @Test fun chooseFilesOpensLargeFilesAndTheNextSheetStagesTheChoice() {
        pdf(); show(); await("lfs-prompt")
        compose.onNodeWithTag("lfs-prompt-choose").performClick()
        compose.waitUntil(10_000) { !open }
        compose.onAllNodesWithTag("commit-sheet").assertCountEquals(0)
        assertEquals(listOf(root.canonicalPath), largeFiles.map { File(it).canonicalPath })
        runBlocking { LfsTracking().let { it.decide(it.plan(root.path), setOf("guide.pdf"), false) } }
        open = true
        compose.waitUntil(10_000) { staged() == setOf("notes.md", "guide.pdf", ".gitattributes") }; idle()
        assertNull(LfsPointer.parse(index().getValue("guide.pdf")))
    }

    /** The tabletop form stays in the back stack, so navigation restores its saved state on return. */
    @Test fun theTabletopFormStagesTheChoiceWhenItsStateIsRestored() {
        pdf()
        val screen = object : LifecycleOwner { override val lifecycle = LifecycleRegistry(this) }
        fun moveTo(state: Lifecycle.State) = instrumentation.runOnMainSync { screen.lifecycle.currentState = state }
        moveTo(Lifecycle.State.RESUMED)
        val restoration = StateRestorationTester(compose)
        restoration.setContent {
            SyncMdTheme {
                CompositionLocalProvider(LocalLifecycleOwner provides screen,
                    LocalOpenLargeFiles provides { largeFiles += it; screen.lifecycle.currentState = Lifecycle.State.CREATED }) {
                    InlineCommitForm(root.path, null, diffVM = model, branchVM = branches)
                }
            }
        }
        await("lfs-prompt")
        compose.onNodeWithTag("lfs-prompt-choose").performClick()
        compose.waitUntil(10_000) { largeFiles.size == 1 }
        // A refresh while the form is behind Large files must not use up the choice.
        instrumentation.runOnMainSync { model.loadDiff() }; idle(); compose.waitForIdle()
        assertEquals(setOf("notes.md"), staged())
        runBlocking { LfsTracking().let { it.decide(it.plan(root.path), setOf("guide.pdf"), true) } }
        restoration.emulateSavedInstanceStateRestore()
        moveTo(Lifecycle.State.RESUMED)
        compose.waitUntil(10_000) { staged() == setOf("notes.md", "guide.pdf", ".gitattributes") }; idle()
        compose.onNodeWithTag("tabletop-include-guide.pdf").assertIsOn()
        compose.onNodeWithTag("tabletop-include-.gitattributes").assertIsOn()
        assertNotNull(LfsPointer.parse(index().getValue("guide.pdf")))
        // Used once: a file unticked afterwards stays out.
        compose.onNodeWithTag("tabletop-include-guide.pdf").performClick()
        compose.waitUntil(10_000) { "guide.pdf" !in staged() }; idle(); compose.waitForIdle()
        assertFalse("guide.pdf" in staged())
    }

    private fun commitThisFile(path: String) {
        instrumentation.runOnMainSync { model.stageOnly(path) { open = true } }; idle(); compose.waitForIdle(); idle()
    }

    /** The tablet panes share one view model, so a choice made for one file must not reach another file's commit. */
    @Test fun aChoiceFromCommitThisFileStaysWithThatFile() {
        pdf(); open = false; show()
        instrumentation.runOnMainSync { model.setRepositoryPath(root.path) }; idle()
        commitThisFile("guide.pdf"); assertFalse(open)
        instrumentation.runOnMainSync { model.chooseLfsFiles(model.lfsPrompt.value!!) }
        // Still undecided: the other file's sheet doesn't ask about it.
        commitThisFile("notes.md"); await("commit-sheet")
        assertEquals(setOf("notes.md"), staged()); assertNull(model.lfsPrompt.value)
        instrumentation.runOnMainSync { open = false }
        runBlocking { LfsTracking().let { it.decide(it.plan(root.path), setOf("guide.pdf"), true) } }
        commitThisFile("notes.md"); await("commit-sheet")
        assertEquals(setOf("notes.md"), staged())
        instrumentation.runOnMainSync { open = false }
        // Its own commit takes the rules along.
        commitThisFile("guide.pdf"); await("commit-sheet")
        assertEquals(setOf("guide.pdf", ".gitattributes"), staged())
        assertNotNull(LfsPointer.parse(index().getValue("guide.pdf")))
    }

    @Test fun aChoiceFromTheCommitSheetDoesNotJoinCommitThisFile() {
        pdf(); show(); await("lfs-prompt")
        compose.onNodeWithTag("lfs-prompt-choose").performClick()
        compose.waitUntil(10_000) { !open }
        runBlocking { LfsTracking().let { it.decide(it.plan(root.path), setOf("guide.pdf"), true) } }
        commitThisFile("notes.md"); await("commit-sheet")
        assertEquals(setOf("notes.md"), staged())
    }

    @Test fun commitThisFileAndTheVaultSyncWaitForTheChoice() {
        pdf()
        Git.open(root).use { it.add().addFilepattern("notes.md").call() }
        var opened = 0; var handedOff: Int? = null
        instrumentation.runOnMainSync { model.setRepositoryPath(root.path) }; idle()
        instrumentation.runOnMainSync { model.stageOnly("guide.pdf") { opened++ } }; idle()
        assertTrue(model.lfsPrompt.value!!.singleFile); assertEquals(0, opened); assertEquals(setOf("notes.md"), staged())
        instrumentation.runOnMainSync { model.useLfs(model.lfsPrompt.value!!) }; idle()
        assertEquals(1, opened); assertEquals(setOf("guide.pdf", ".gitattributes"), staged())
        instrumentation.runOnMainSync { model.withLfsReviewed { handedOff = it } }; idle()
        assertEquals(2, handedOff)
        // The same commit with a file another app staged without a choice.
        File(root, "clip.mp4").writeBytes(byteArrayOf(0, 1)); Git.open(root).use { it.add().addFilepattern("clip.mp4").call() }
        handedOff = null
        instrumentation.runOnMainSync { model.loadDiff() }; idle()
        instrumentation.runOnMainSync { model.withLfsReviewed { handedOff = it } }; idle()
        assertNull(handedOff); assertNotNull(model.lfsPrompt.value)
        instrumentation.runOnMainSync { model.useLfs(model.lfsPrompt.value!!) }; idle()
        assertEquals(3, handedOff)
        assertNotNull(LfsPointer.parse(index().getValue("clip.mp4")))
    }
}
