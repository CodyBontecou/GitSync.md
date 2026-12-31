package com.bontecou.syncmd

import android.graphics.Bitmap
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.Density
import androidx.lifecycle.SavedStateHandle
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.services.files.RepositoryFiles
import kotlinx.coroutines.runBlocking
import com.bontecou.syncmd.services.git.SampleRepository
import com.bontecou.syncmd.ui.screens.FileEditorScreen
import com.bontecou.syncmd.ui.screens.FilesScreen
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.FileEditorViewModel
import com.bontecou.syncmd.ui.viewmodels.FilesViewModel
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class FilesScreenTest {
    @get:Rule val compose = createComposeRule()
    private lateinit var workspace: File
    private lateinit var root: File

    @Before fun setup() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        workspace = File(context.cacheDir, "file-ui-${UUID.randomUUID()}")
        root = SampleRepository.openOrCreate(workspace)
    }
    @After fun cleanup() { workspace.deleteRecursively() }

    private fun waitFor(tag: String) = compose.waitUntil(10_000) {
        compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
    }
    private fun capture(name: String) {
        compose.waitForIdle()
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val file = File(context.getExternalFilesDir(null), "parity-evidence/$name.png")
        file.parentFile!!.mkdirs()
        file.outputStream().use { compose.onRoot().captureToImage().asAndroidBitmap().compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    @Test fun atomicFileSaveWorksInAndroidMediaStorage() = runBlocking {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        @Suppress("DEPRECATION")
        val media = context.externalMediaDirs.firstOrNull() ?: error("Emulator media storage is unavailable")
        val folder = File(media, "file-editor-test-${UUID.randomUUID()}").apply { mkdirs() }
        try {
            val file = File(folder, "note.md").apply { writeText("Original") }
            val service = RepositoryFiles()
            service.save(folder.path, service.read(folder.path, "note.md"), "Saved on Android media")
            assertEquals("Saved on Android media", file.readText())
            assertTrue(folder.listFiles()!!.none { it.name.startsWith(".gitsync-save-") })
        } finally { folder.deleteRecursively() }
    }

    @Test fun browserCreatesRenamesAndOpensFiles() {
        val opened = AtomicReference<String>()
        val viewModel = FilesViewModel()
        compose.setContent {
            SyncMdTheme(darkTheme = false) {
                FilesScreen(root.path, "", {}, { opened.set(it) }, {}, viewModel)
            }
        }
        waitFor("file-row-notes.md")
        compose.onNodeWithContentDescription("New file").performClick()
        // A name that already exists is refused inline.
        compose.onNodeWithTag("filename-input").performTextReplacement("notes")
        compose.onNodeWithText("notes.md already exists", substring = true).assertIsDisplayed()
        compose.onNodeWithTag("filename-confirm").assertIsNotEnabled()
        compose.onNodeWithTag("filename-input").performTextReplacement("new note")
        compose.onNodeWithText("Create & open").performClick()
        compose.waitUntil(10_000) { opened.get() == "new note.md" }
        waitFor("file-row-new note.md")
        compose.onNodeWithTag("file-row-new note.md").performTouchInput { longClick() }
        compose.onNodeWithTag("file-action-rename").performClick()
        compose.onNodeWithTag("filename-input").performTextReplacement("renamed.md")
        compose.onNodeWithTag("filename-confirm").performClick()
        waitFor("file-row-renamed.md")
        assertFalse(File(root, "new note.md").exists())
        assertTrue(File(root, "renamed.md").exists())
        compose.onNodeWithText("renamed.md", substring = false).performClick()
        compose.waitUntil(10_000) { opened.get() == "renamed.md" }
        capture("files-light")
    }

    private fun askToDelete(folder: String) {
        waitFor("file-row-$folder")
        compose.onNodeWithTag("file-row-$folder").performTouchInput { longClick() }
        compose.onNodeWithTag("file-action-delete").performClick()
    }

    @Test fun folderWithContentsIsDeletedOnlyAfterConfirmation() {
        val folder = File(root, "archive")
        File(folder, "old/older").mkdirs()
        File(folder, "a.md").writeText("a")
        File(folder, "old/.hidden").writeText("b")
        val viewModel = FilesViewModel()
        compose.setContent { SyncMdTheme(darkTheme = false) { FilesScreen(root.path, "", {}, {}, {}, viewModel) } }
        askToDelete("archive")
        waitFor("file-confirm-accept")
        // Names the folder, counts everything inside (2 folders, 2 files) and warns about uncommitted files.
        compose.onNodeWithText("“archive” and everything in it", substring = true).assertIsDisplayed()
        compose.onNodeWithText("4 items", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Files you haven’t committed can’t be recovered.", substring = true).assertIsDisplayed()
        capture("delete-folder-confirmation")
        compose.onNodeWithTag("file-confirm-cancel").performClick()
        compose.onNodeWithTag("file-confirm-accept").assertDoesNotExist()
        assertEquals("a", File(folder, "a.md").readText())

        askToDelete("archive")
        waitFor("file-confirm-accept")
        compose.onNodeWithTag("file-confirm-accept").performClick()
        compose.waitUntil(10_000) { viewModel.state.value.let { state -> !state.isLoading && state.entries.none { it.name == "archive" } } }
        compose.onNodeWithTag("file-row-archive").assertDoesNotExist()
        assertFalse(folder.exists())
        assertTrue(File(root, "notes.md").exists())
    }

    @Test fun folderWithANestedRepositoryIsRefusedWithAReason() {
        val nested = File(root, "projects/app/.git").apply { mkdirs() }
        val viewModel = FilesViewModel()
        compose.setContent { SyncMdTheme { FilesScreen(root.path, "", {}, {}, {}, viewModel) } }
        askToDelete("projects")
        waitFor("folder-delete-failed")
        compose.onNodeWithText("another Git repository inside it", substring = true).assertIsDisplayed()
        compose.onNodeWithTag("file-confirm-accept").assertDoesNotExist()
        compose.onNodeWithTag("folder-delete-failed-ok").performClick()
        compose.onNodeWithTag("folder-delete-failed").assertDoesNotExist()
        assertTrue(nested.exists())
    }

    @Test fun partialFolderDeletionNamesTheItemAndReloadsTheList() {
        val folder = File(root, "archive")
        val inner = File(folder, "inner").apply { mkdirs() }
        File(inner, "one.md").writeText("1")
        val viewModel = FilesViewModel()
        compose.setContent { SyncMdTheme { FilesScreen(root.path, "", {}, {}, {}, viewModel) } }
        askToDelete("archive")
        waitFor("file-confirm-accept")
        assertTrue(folder.setWritable(false))
        try {
            compose.onNodeWithTag("file-confirm-accept").performClick()
            waitFor("folder-delete-failed")
            compose.onNodeWithText("“archive/inner” couldn’t be deleted", substring = true).assertIsDisplayed()
            compose.onNodeWithText("Already deleted: 1 item.", substring = true).assertIsDisplayed()
            // The reload after the failure must not take the message away.
            compose.waitUntil(10_000) { !viewModel.state.value.isLoading && !viewModel.state.value.isMutating }
            compose.onNodeWithTag("folder-delete-failed").assertExists()
        } finally { folder.setWritable(true) }
        assertTrue(inner.isDirectory)
        assertFalse(File(inner, "one.md").exists())
    }

    @Test fun failedCreationCanRetryAfterEditingTheName() {
        val opened = AtomicReference<String>()
        val viewModel = FilesViewModel()
        compose.setContent { SyncMdTheme { FilesScreen(root.path, "", {}, { opened.set(it) }, {}, viewModel) } }
        waitFor("file-row-notes.md")
        compose.onNodeWithContentDescription("New file").performClick()
        compose.onNodeWithTag("filename-input").performTextReplacement("recovered")
        compose.onNodeWithTag("filename-confirm").assertIsEnabled()
        // Exercise an actual backend rejection without a filesystem change whose
        // observer refresh could independently clear the error under test.
        compose.runOnIdle { viewModel.create("invalid\nname.md", false) {} }
        compose.waitUntil(10_000) { viewModel.state.value.error != null && !viewModel.state.value.isMutating }
        compose.onNodeWithTag("filename-dialog").assertExists()
        // Date shortcuts and manual edits must both clear the operation failure.
        compose.onNodeWithTag("newfile-today").performClick()
        compose.onNodeWithTag("filename-confirm").assertIsEnabled()
        compose.runOnIdle { viewModel.create("invalid\nname.md", false) {} }
        compose.waitUntil(10_000) { viewModel.state.value.error != null && !viewModel.state.value.isMutating }
        compose.onNodeWithTag("filename-input").performTextReplacement("recovered")
        compose.onNodeWithTag("filename-confirm").assertIsEnabled().performClick()
        compose.waitUntil(10_000) { opened.get() == "recovered.md" }
        assertTrue(File(root, "recovered.md").isFile)
    }

    @Test fun pastedFilenameControlsAreVisibleSpacesBeforeCreation() {
        val opened = AtomicReference<String>()
        val viewModel = FilesViewModel()
        compose.setContent { SyncMdTheme { FilesScreen(root.path, "", {}, { opened.set(it) }, {}, viewModel) } }
        waitFor("file-row-notes.md")
        compose.onNodeWithContentDescription("New file").performClick()
        compose.onNodeWithTag("filename-input").performTextReplacement("qa\r\nedge\ttest")
        compose.onNodeWithTag("filename-input").assertTextContains("qa edge test", substring = false)
        compose.onNodeWithTag("filename-confirm").assertIsEnabled().performClick()
        compose.waitUntil(10_000) { opened.get() == "qa edge test.md" }
        assertTrue(File(root, "qa edge test.md").isFile)
        assertFalse(root.listFiles()!!.any { it.name.any(Char::isISOControl) })
    }

    @Test fun editorAutosavesAndBackSavesExactContent() {
        val closed = AtomicInteger()
        val viewModel = FileEditorViewModel(SavedStateHandle())
        compose.setContent { SyncMdTheme(darkTheme = false) { FileEditorScreen(root.path, "notes.md", { closed.incrementAndGet() }, viewModel) } }
        waitFor("file-editor-input")
        val draft = "# Edited on Android\n\nUnicode: 안녕하세요 🌱\n"
        compose.onNodeWithTag("file-editor-input").performTextReplacement(draft)
        compose.waitUntil(10_000) { !viewModel.state.value.isDirty && !viewModel.state.value.autosaving }
        assertEquals(draft, File(root, "notes.md").readText())
        compose.onNodeWithText("Saved", substring = true).assertIsDisplayed()
        // Back right after typing writes the draft first, then leaves.
        compose.onNodeWithTag("file-editor-input").performTextReplacement(draft + "More\n")
        compose.onNodeWithContentDescription("Back").performClick()
        compose.waitUntil(10_000) { closed.get() == 1 }
        assertEquals(draft + "More\n", File(root, "notes.md").readText())
    }

    @Test fun renameKeepsUnsavedDraftAndRestoresTheNewPath() {
        val savedState = SavedStateHandle()
        val viewModel = FileEditorViewModel(savedState)
        val original = File(root, "notes.md").readText()
        compose.setContent { SyncMdTheme { FileEditorScreen(root.path, "notes.md", {}, viewModel) } }
        waitFor("file-editor-input")
        compose.onNodeWithTag("file-editor-input").performTextReplacement("Draft survives rename")
        compose.waitUntil(10_000) { !viewModel.state.value.isDirty }
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Rename file").performClick()
        compose.onNodeWithTag("filename-input").performTextReplacement("renamed draft.md")
        compose.onNodeWithTag("filename-confirm").performClick()
        compose.waitUntil(10_000) { !viewModel.state.value.isSaving && viewModel.state.value.document?.path == "renamed draft.md" }
        assertFalse(File(root, "notes.md").exists())
        assertNotEquals(original, File(root, "renamed draft.md").readText())
        assertEquals("Draft survives rename", File(root, "renamed draft.md").readText())
        assertEquals("Draft survives rename", viewModel.state.value.draft)
        val restored = FileEditorViewModel(savedState)
        compose.runOnIdle { restored.open(root.path, "notes.md") }
        compose.waitUntil(10_000) { !restored.state.value.isLoading }
        assertEquals("renamed draft.md", restored.state.value.document?.path)
        assertEquals("Draft survives rename", restored.state.value.draft)
    }

    @Test fun editorPreservesDraftWhenAnExternalEditorChangesTheFile() {
        val viewModel = FileEditorViewModel(SavedStateHandle())
        compose.setContent { SyncMdTheme { FileEditorScreen(root.path, "notes.md", {}, viewModel) } }
        waitFor("file-editor-input")
        compose.onNodeWithTag("file-editor-input").performTextReplacement("My unsaved draft")
        // Another app writes before the autosave runs; the autosave must not overwrite it.
        File(root, "notes.md").writeText("Newer content from another app")
        compose.waitUntil(10_000) { viewModel.state.value.error != null }
        compose.onNodeWithText("File operation failed").assertIsDisplayed()
        assertEquals("Newer content from another app", File(root, "notes.md").readText())
        assertEquals("My unsaved draft", viewModel.state.value.draft)
        assertTrue(viewModel.state.value.isDirty)
        compose.onNodeWithText("Keep editing").performClick()
        compose.onNodeWithTag("file-editor-input").assertTextEquals("My unsaved draft")
    }

    @Test fun binaryFallbackAllowsConfirmedDeletionWithoutTextEditing() {
        File(root, "binary.dat").writeBytes(byteArrayOf(1, 0, 2))
        val closed = AtomicInteger()
        val viewModel = FileEditorViewModel(SavedStateHandle())
        compose.setContent { SyncMdTheme { FileEditorScreen(root.path, "binary.dat", { closed.incrementAndGet() }, viewModel) } }
        compose.waitUntil(10_000) { !viewModel.state.value.isLoading }
        compose.onNodeWithTag("file-editor-input").assertDoesNotExist()
        compose.onNodeWithText("This binary file cannot be edited as text.").assertIsDisplayed()
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Delete file").performClick()
        compose.onNodeWithText("Delete file?").assertIsDisplayed()
        compose.onNodeWithText("Cancel").performClick()
        assertTrue(File(root, "binary.dat").exists())
        compose.onNodeWithContentDescription("More").performClick()
        compose.onNodeWithText("Delete file").performClick()
        compose.onNodeWithText("Delete", substring = false).performClick()
        compose.waitUntil(10_000) { closed.get() == 1 }
        assertFalse(File(root, "binary.dat").exists())
    }

    @Test fun editorRendersInBothThemesAndLargeFontWithoutLosingDraft() {
        val dark = mutableStateOf(false)
        val scale = mutableStateOf(1f)
        val viewModel = FileEditorViewModel(SavedStateHandle())
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, scale.value)) {
                SyncMdTheme(darkTheme = dark.value) { FileEditorScreen(root.path, "notes.md", {}, viewModel) }
            }
        }
        waitFor("file-editor-input")
        compose.onNodeWithTag("file-editor-input").performTextReplacement("# Notes\n\nA file editor with syntax highlighting.\n\n- Keep the cursor stable\n- Save to the working tree\n")
        capture("editor-light")
        compose.runOnIdle { dark.value = true }
        capture("editor-dark")
        compose.runOnIdle { scale.value = 1.6f }
        compose.onNodeWithText("Commit", substring = false).assertIsDisplayed()
        compose.onNodeWithContentDescription("Back").assertIsDisplayed()
        capture("editor-dark-large-font")
        assertEquals("# Notes\n\nA file editor with syntax highlighting.\n\n- Keep the cursor stable\n- Save to the working tree\n", viewModel.state.value.draft)
    }
}
