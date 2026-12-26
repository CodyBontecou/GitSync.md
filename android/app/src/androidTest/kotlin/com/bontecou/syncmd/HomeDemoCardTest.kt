package com.bontecou.syncmd

import android.content.Context
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.core.app.ActivityScenario
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.services.git.SampleRepository
import org.junit.After
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import java.io.File

/** Issue #461: Home shows "Ready for your own notes?" while the on-device sample is the only vault. */
class HomeDemoCardTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val context: Context get() = InstrumentationRegistry.getInstrumentation().targetContext
    private var original: Map<String, *> = emptyMap<String, Any>()
    private val guide get() = context.getSharedPreferences("app_guide", Context.MODE_PRIVATE)
    private var originalGuide: Map<String, *> = emptyMap<String, Any>()
    private var scenario: ActivityScenario<MainActivity>? = null

    @Before fun setup() {
        val prefs = context.getSharedPreferences("sync_md_prefs", Context.MODE_PRIVATE)
        original = prefs.all.toMap()
        originalGuide = guide.all.toMap()
        check(guide.edit().clear().putBoolean("initialized", true).putBoolean("completed", true)
            .putInt("notes_seen", BuildConfig.VERSION_CODE).remove("pending").commit())
        val root = SampleRepository.openOrCreate(File(context.filesDir, "sample-workspace")).canonicalFile
        prefs.edit().clear()
            .putInt("repository_count", 1)
            .putString("repo_0_name", "Sample")
            .putString("repo_0_path", root.path)
            .putString("repo_0_alias", "")
            .putLong("repo_0_date", System.currentTimeMillis())
            .commit()
    }

    @After fun teardown() {
        scenario?.close()
        restore(guide, originalGuide)
        restore(context.getSharedPreferences("sync_md_prefs", Context.MODE_PRIVATE), original)
    }

    private fun restore(prefs: android.content.SharedPreferences, original: Map<String, *>) {
        val edit = prefs.edit().clear()
        original.forEach { (k, v) ->
            when (v) {
                is Boolean -> edit.putBoolean(k, v); is Int -> edit.putInt(k, v); is Long -> edit.putLong(k, v)
                is Float -> edit.putFloat(k, v); is String -> edit.putString(k, v)
                is Set<*> -> edit.putStringSet(k, v.filterIsInstance<String>().toSet())
            }
        }
        edit.commit()
    }

    @Test fun demoCardShowsAndOpensAddVaultChoices() {
        scenario = ActivityScenario.launch(MainActivity::class.java)
        compose.waitUntil(15_000) { compose.onAllNodesWithTag("home-demo-card").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Ready for your own notes?").assertExists()
        compose.onNodeWithTag("home-demo-use-own").performClick()
        compose.waitUntil(10_000) { compose.onAllNodesWithTag("add-vault-screen").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("add-way-github").assertExists()
    }
}
