package com.bontecou.syncmd

import android.content.Intent
import android.net.Uri
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import androidx.test.platform.app.InstrumentationRegistry
import com.bontecou.syncmd.obsidian.ObsidianConnections
import com.bontecou.syncmd.security.RepositoryCredentialStore
import com.bontecou.syncmd.services.git.SampleQaFixtures
import com.bontecou.syncmd.services.github.*
import com.bontecou.syncmd.services.obsidian.ObsidianHandoff
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import java.io.File
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.UUID

/**
 * A syncmd://obsidian/connect VIEW intent, dispatched through the manifest's exported intent filter
 * to the real MainActivity, only shows "Connect Obsidian?". Nothing is written to the vault until
 * Connect is tapped, and Cancel leaves it unwritten. The vault, account and connection are seeded
 * into the app's own stores and removed afterwards.
 */
class ObsidianIntentConfirmationTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private val stores = listOf("github_session", "repository_credentials", "obsidian_connections")
    private lateinit var root: File
    private lateinit var previousRepositories: Map<String, Any?>
    private lateinit var previousGuide: Map<String, Any?>

    @Before fun seed() {
        val prefs = app.getSharedPreferences("sync_md_prefs", 0)
        previousRepositories = prefs.all.toMap()
        previousGuide = app.getSharedPreferences("app_guide", 0).all.toMap()
        root = File(app.filesDir, "obsidian-intent-${UUID.randomUUID()}/Notes").canonicalFile.apply { mkdirs() }
        val remote = "https://github.com/fixture/notes.git"
        SampleQaFixtures.createObsidianVault(root, remote)
        assertTrue(app.getSharedPreferences("app_guide", 0).edit().putBoolean("initialized", true).putBoolean("completed", true).putInt("page", 0).remove("pending").commit())
        assertTrue(prefs.edit().putInt("repository_count", 1).putString("repo_0_name", "Notes").putString("repo_0_path", root.path)
            .putString("repo_0_alias", "").putLong("repo_0_date", 17).commit())
        val auth = GitHubAuthManager(app)
        auth.saveValidatedToken("synthetic-intent-token", GitHubUser("fixture-owner", "Fixture Author", "fixture@example.invalid", null, 917))
        val credentials = RepositoryCredentialStore(app)
        credentials.updateConnection(root.path, remote, RepositoryCredentialStore.Choice.GITHUB, null, credentials.recordVersion(root.path), "github:917") {}
        val request = runBlocking { ObsidianConnections(app, auth, credentials).prepare(root.path) }
        val key = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair().public as ECPublicKey
        fun coordinate(value: BigInteger) = value.toByteArray().takeLast(32).toByteArray().let { ByteArray(32 - it.size) + it }
        file("recipient").writeText(JSONObject().put("version", 1).put("requestID", request.requestID)
            .put("publicKey", Base64.getEncoder().encodeToString(byteArrayOf(4) + coordinate(key.w.affineX) + coordinate(key.w.affineY))).toString())
        link = "syncmd://obsidian/connect?repoID=${request.repoID}&requestID=${request.requestID}&vault=Notes"
    }
    @After fun cleanup() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            Stage.values().forEach { stage -> ActivityLifecycleMonitorRegistry.getInstance().getActivitiesInStage(stage).forEach { it.finish() } }
        }
        root.parentFile?.deleteRecursively()
        app.getSharedPreferences("sync_md_prefs", 0).edit().clear().apply { previousRepositories.forEach { (k, v) -> when (v) {
            is String -> putString(k, v); is Int -> putInt(k, v); is Long -> putLong(k, v); is Boolean -> putBoolean(k, v); is Float -> putFloat(k, v) } } }.commit()
        app.getSharedPreferences("app_guide", 0).edit().clear().apply { previousGuide.forEach { (k, v) -> when (v) {
            is String -> putString(k, v); is Int -> putInt(k, v); is Long -> putLong(k, v); is Boolean -> putBoolean(k, v) } } }.commit()
        stores.forEach { app.getSharedPreferences(it, 0).edit().clear().commit() }
    }
    private lateinit var link: String
    private fun file(name: String) = File(root, "${ObsidianHandoff.DIRECTORY}/$name.json")
    private fun dialogShown() = compose.onAllNodesWithText("Connect Obsidian?").fetchSemanticsNodes().isNotEmpty()

    @Test fun exportedConnectLinkShowsTheDialogAndWritesNothingUntilApproved() {
        // Dispatched through the intent filter (no component), like a link from another app.
        app.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link)).setPackage(app.packageName)
            .addCategory(Intent.CATEGORY_BROWSABLE).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        compose.waitUntil(30_000) { dialogShown() }
        compose.onNodeWithText("Connect Obsidian?").assertIsDisplayed()
        assertFalse(file("response").exists())
        compose.onNodeWithText("Cancel").performClick()
        compose.waitUntil(10_000) { !dialogShown() }
        assertFalse(file("response").exists())
    }
}
