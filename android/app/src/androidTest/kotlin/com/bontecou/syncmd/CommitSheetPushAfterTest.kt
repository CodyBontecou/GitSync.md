package com.bontecou.syncmd

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.services.git.SampleRepository
import com.bontecou.syncmd.storage.CommitSheetPreferences
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.File
import java.util.UUID

/** Issue #581: the commit sheet's "Push right after" is on by default and remembered for every vault. */
class CommitSheetPushAfterTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context: Context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val stores = listOf("app_guide", "sync_md_prefs", CommitSheetPreferences.PREFS)
    private val originals = mutableMapOf<String, Map<String, *>>()
    private val workspaces = mutableListOf<File>()
    private var scenario: ActivityScenario<MainActivity>? = null
    private fun prefs(name: String): SharedPreferences = context.getSharedPreferences(name, Context.MODE_PRIVATE)

    @Before fun setup() {
        stores.forEach { originals[it] = prefs(it).all.toMap() }
        check(prefs("app_guide").edit().clear().putBoolean("initialized", true).putBoolean("completed", true)
            .putInt("notes_seen", BuildConfig.VERSION_CODE).putString("notes_seen_version", BuildConfig.VERSION_NAME).commit())
        check(prefs(CommitSheetPreferences.PREFS).edit().clear().commit())
        CommitSheetPreferences.forgetLoaded()
        // Each sample repository starts with an uncommitted notes.md edit, so its commit button shows.
        val catalog = prefs("sync_md_prefs").edit().clear().putInt("repository_count", 2)
        listOf("First vault", "Second vault").forEachIndexed { index, name ->
            val workspace = File(context.filesDir, "push-after-${UUID.randomUUID()}").also { workspaces += it }
            catalog.putString("repo_${index}_name", name).putString("repo_${index}_path", SampleRepository.openOrCreate(workspace).canonicalPath)
                .putString("repo_${index}_alias", "").putLong("repo_${index}_date", System.currentTimeMillis())
        }
        check(catalog.commit())
    }

    @After fun teardown() {
        scenario?.close()
        originals.forEach { (name, values) ->
            val edit = prefs(name).edit().clear()
            values.forEach { (k, v) ->
                when (v) {
                    is Boolean -> edit.putBoolean(k, v); is Int -> edit.putInt(k, v); is Long -> edit.putLong(k, v)
                    is Float -> edit.putFloat(k, v); is String -> edit.putString(k, v)
                    is Set<*> -> edit.putStringSet(k, v.filterIsInstance<String>().toSet())
                }
            }
            edit.commit()
        }
        CommitSheetPreferences.forgetLoaded()
        workspaces.forEach { it.deleteRecursively() }
    }

    private fun await(tag: String, present: Boolean = true) = compose.waitUntil(15_000) {
        compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() == present
    }

    private fun openVault(name: String) {
        scenario = ActivityScenario.launch(MainActivity::class.java)
        compose.waitUntil(15_000) { compose.onAllNodesWithText(name).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodesWithText(name).onFirst().performClick()
    }

    private fun openSheet() {
        await("vault-commit")
        compose.waitUntil(15_000) { runCatching { compose.onNodeWithTag("vault-commit").assertIsEnabled() }.isSuccess }
        compose.onNodeWithTag("vault-commit").performClick()
        await("commit-sheet-push-after")
    }

    private fun closeSheet() {
        // The sheet ignores Back while it stages or loads.
        compose.waitUntil(15_000) { runCatching { compose.onNodeWithTag("commit-sheet-local").assertIsEnabled() }.isSuccess }
        androidx.test.espresso.Espresso.pressBack()
        await("commit-sheet", present = false)
    }

    @Test fun offIsRememberedAfterReopeningRestartingAndInAnotherVault() {
        openVault("First vault")
        openSheet()
        compose.onNodeWithTag("commit-sheet-push-after").performScrollTo().assertIsOn()
        compose.onNodeWithTag("commit-sheet-push").assertExists()
        compose.onNodeWithTag("commit-sheet-push-after").performClick().assertIsOff()
        compose.onNodeWithTag("commit-sheet-push").assertDoesNotExist()
        closeSheet()

        openSheet()
        compose.onNodeWithTag("commit-sheet-push-after").assertIsOff()
        compose.onNodeWithTag("commit-sheet-push").assertDoesNotExist()
        closeSheet()

        // What a restarted process sees: nothing in memory, only the saved preference.
        scenario?.close()
        CommitSheetPreferences.forgetLoaded()
        openVault("Second vault")
        openSheet()
        compose.onNodeWithTag("commit-sheet-push-after").assertIsOff()
        compose.onNodeWithTag("commit-sheet-push").assertDoesNotExist()

        compose.onNodeWithTag("commit-sheet-push-after").performScrollTo().performClick().assertIsOn()
        compose.onNodeWithTag("commit-sheet-push").assertExists()
        assertEquals(true, prefs(CommitSheetPreferences.PREFS).all[CommitSheetPreferences.KEY_PUSH_RIGHT_AFTER])
    }
}
