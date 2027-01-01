package com.bontecou.syncmd

import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.runner.lifecycle.ActivityLifecycleCallback
import androidx.test.runner.lifecycle.ActivityLifecycleMonitorRegistry
import androidx.test.runner.lifecycle.Stage
import com.bontecou.syncmd.automation.*
import com.bontecou.syncmd.services.automation.*
import com.bontecou.syncmd.services.git.*
import kotlinx.coroutines.runBlocking
import org.eclipse.jgit.api.Git
import org.junit.*
import org.junit.Assert.*
import java.io.File
import java.util.UUID

/** The real launcher shortcut, links and foreground service on app-owned vaults with on-device remotes. */
class SyncAllTransportTest {
    @get:Rule val compose = createEmptyComposeRule()
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val names = listOf("sync_md_prefs", "app_guide", SyncAllApprovalStore.PREFERENCES)
    private lateinit var originals: Map<String, Map<String, *>>
    private lateinit var workspace: File
    private lateinit var changed: File; private lateinit var clean: File; private lateinit var conflicted: File
    private lateinit var before: Map<File, String>
    private val store get() = SyncAllApprovalStore(context)
    private val activities = java.util.concurrent.CopyOnWriteArrayList<MainActivity>()
    private val observer = ActivityLifecycleCallback { activity, stage -> if (activity is MainActivity && stage == Stage.CREATED) activities += activity }

    @Before fun setup() {
        originals = names.associateWith { context.getSharedPreferences(it, 0).all.toMap() }
        ActivityLifecycleMonitorRegistry.getInstance().addLifecycleCallback(observer)
        workspace = File(context.filesDir, "sync-all-${UUID.randomUUID()}").canonicalFile.apply { mkdir() }
        fun vault(name: String, dirty: Boolean): File {
            SampleQaFixtures.seedRemoteOnlyBranch(File(workspace, name), File(workspace, "peer"), dirty)
            return File(workspace, "$name/sample-repository")
        }
        changed = vault("Changed", true); clean = vault("Clean", false); conflicted = vault("Conflicted", false)
        SampleQaFixtures.markConflicted(conflicted)
        before = listOf(changed, clean, conflicted).associateWith(::remoteHead)
        register(changed, clean, conflicted)
        assertTrue(context.getSharedPreferences(SyncAllApprovalStore.PREFERENCES, 0).edit().clear().commit())
        assertTrue(context.getSharedPreferences("app_guide", 0).edit().clear().putBoolean("initialized", true).putBoolean("completed", true)
            .putInt("notes_seen", BuildConfig.VERSION_CODE).commit())
    }
    @After fun cleanup() {
        waitUntilIdle()
        instrumentation.runOnMainSync { activities.filterNot { it.isDestroyed }.forEach { it.finish() } }
        ActivityLifecycleMonitorRegistry.getInstance().removeLifecycleCallback(observer)
        VaultShortcutRequests.pending.value?.let(VaultShortcutRequests::consume); RepositoryCallbackRequests.clear()
        context.getSystemService(android.app.NotificationManager::class.java).cancelAll()
        originals.forEach { (name, values) ->
            val edit = context.getSharedPreferences(name, 0).edit().clear()
            values.forEach { (key, value) -> when (value) {
                is String -> edit.putString(key, value); is Int -> edit.putInt(key, value); is Long -> edit.putLong(key, value)
                is Boolean -> edit.putBoolean(key, value); is Float -> edit.putFloat(key, value)
                is Set<*> -> edit.putStringSet(key, value.map { it as String }.toSet())
            } }
            assertTrue(edit.commit())
        }
        workspace.deleteRecursively()
    }

    private fun register(vararg vaults: File) {
        val edit = context.getSharedPreferences("sync_md_prefs", 0).edit().clear().putInt("repository_count", vaults.size)
        vaults.forEachIndexed { i, root -> edit.putString("repo_${i}_name", root.parentFile!!.name).putString("repo_${i}_path", root.path).putLong("repo_${i}_date", 17) }
        assertTrue(edit.commit())
    }
    private fun remoteHead(root: File) = Git.open(File(root.parentFile, "sample-remote.git")).use { it.repository.resolve("refs/heads/main").name }
    private fun runner() = SyncAllRunner(RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(), { "QA" to "qa@example.invalid" }),
        PullAllCatalog(context)::snapshot, { path -> RepositoryShortcutService.accountBinding(path,
            com.bontecou.syncmd.services.github.GitHubAuthManager(context), com.bontecou.syncmd.security.RepositoryCredentialStore(context)) })
    private fun reviewed() = runBlocking { runner().review().vaults }
    private fun request(suffix: String = "?message=Approved") = RepositoryCallbackProtocol.parse("syncmd://x-callback-url/sync-all$suffix")
    private fun tapLauncherShortcut() = context.startActivity(VaultShortcutActivity.intent(context, VaultShortcutActivity.SYNC_ALL, null))
    private fun openLink(link: String) = context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link)).setPackage(context.packageName).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    private fun waitUntil(what: String, done: () -> Boolean) {
        val deadline = android.os.SystemClock.uptimeMillis() + 60_000
        while (!done()) { check(android.os.SystemClock.uptimeMillis() < deadline) { "Timed out: $what" }; android.os.SystemClock.sleep(25) }
    }
    private fun waitUntilIdle() = waitUntil("run ends") { SyncAllRuns.latest.value?.busy != true }
    private fun awaitRun(after: String?): SyncAllRun {
        waitUntil("run finishes") { SyncAllRuns.latest.value.let { it != null && it.id != after && !it.busy } }
        return SyncAllRuns.latest.value!!
    }
    private fun awaitTag(tag: String) = compose.waitUntil(20_000) {
        try { compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty() } catch (_: IllegalStateException) { false }
    }
    private fun assertNothingPushed(latest: String?) {
        assertEquals(latest, SyncAllRuns.latest.value?.id)
        before.forEach { (root, head) -> assertEquals(head, remoteHead(root)) }
        Git.open(changed).use { assertEquals(setOf("README.md"), it.status().call().modified) }
    }

    @Test fun unapprovedCallersOnlyReachTheReviewAndPushNothing() {
        val latest = SyncAllRuns.latest.value?.id
        openLink("syncmd://authorized-callback/${"A".repeat(43)}"); awaitTag("callback-screen")
        assertNothingPushed(latest)
        tapLauncherShortcut(); awaitTag("sync-all-screen"); awaitTag("sync-all-vault-Changed")
        assertNothingPushed(latest)
        openLink("syncmd://x-callback-url/sync-all?message=Requested"); awaitTag("sync-all-request-message")
        compose.waitForIdle(); assertNothingPushed(latest)
        // A link whose approval was revoked is as good as unknown.
        val issued = store.issueLink(reviewed(), request()); store.revoke(issued.approval.id)
        openLink(issued.link); instrumentation.waitForIdleSync(); android.os.SystemClock.sleep(500)
        assertNothingPushed(latest)
    }

    /** The intent the launcher holds for the static shortcut, without driving any launcher's own screens. */
    @Test fun installedShortcutOpensTheReviewThroughThePrivateTrampoline() {
        val shortcut = context.getSystemService(android.content.pm.ShortcutManager::class.java).manifestShortcuts.single { it.id == "sync-all" }
        assertTrue(shortcut.isEnabled); assertEquals(context.getString(R.string.sync_all_title), shortcut.shortLabel.toString())
        val intent = shortcut.intent!!
        assertEquals(VaultShortcutActivity.SYNC_ALL, intent.getStringExtra(VaultShortcutActivity.ACTION))
        val target = context.packageManager.resolveActivity(intent, 0)!!.activityInfo
        assertEquals(context.packageName, target.packageName); assertEquals(VaultShortcutActivity::class.java.name, target.name)
        assertFalse("Other apps could start it", target.exported)
        val latest = SyncAllRuns.latest.value?.id
        context.startActivity(Intent(intent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); awaitTag("sync-all-vault-Changed")
        assertNothingPushed(latest)
    }

    @Test fun approvedLauncherShortcutRunsInTheBackgroundAndItsSummaryNamesTheConflict() {
        store.approveLauncher(reviewed(), request())
        val latest = SyncAllRuns.latest.value?.id
        tapLauncherShortcut(); val run = awaitRun(latest)
        assertEquals(SyncAllRunState.COMPLETE, run.state)
        assertEquals(listOf(SyncAllOutcome.SYNCED, SyncAllOutcome.UNCHANGED, SyncAllOutcome.ATTENTION), run.results.map { it.outcome })
        assertTrue("The app was opened", activities.isEmpty())
        Git.open(changed).use { assertEquals("Approved", it.log().setMaxCount(1).call().single().fullMessage) }
        assertNotEquals(before[changed], remoteHead(changed))
        listOf(clean, conflicted).forEach { assertEquals(before[it], remoteHead(it)) }
        if (context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            val manager = context.getSystemService(android.app.NotificationManager::class.java)
            waitUntil("summary") { manager.activeNotifications.any { it.id == SyncAllRunService.NOTIFICATION && !it.isOngoing } }
            val text = manager.activeNotifications.single { it.id == SyncAllRunService.NOTIFICATION }.notification.extras
                .getCharSequence(android.app.Notification.EXTRA_BIG_TEXT).toString()
            assertTrue(text, text.startsWith(context.getString(R.string.sync_all_counts, 1, 1, 1)) && "Conflicted" in text && workspace.path !in text)
        }
    }

    @Test fun authorizedLinkReturnsOnlyCountsOnceAndSkipsVaultsAddedLater() {
        register(clean)
        val issued = store.issueLink(reviewed(), request("?message=Approved&x-success=caller%3A%2F%2Fdone&x-error=caller%3A%2F%2Ffailed"))
        assertFalse(context.getSharedPreferences(SyncAllApprovalStore.PREFERENCES, 0).all.toString().contains(issued.link.substringAfterLast('/')))
        register(clean, changed)
        val latest = SyncAllRuns.latest.value?.id
        openLink(issued.link); val run = awaitRun(latest)
        assertEquals(listOf(true, false), run.results.map { it.approved })
        assertEquals(before[changed], remoteHead(changed))
        var returned: Uri? = null
        waitUntil("result is stored") { BackgroundCallbackDelivery.destination(context, run.id)?.also { returned = Uri.parse(it) } != null }
        assertEquals("failed", returned!!.host); assertEquals("1", returned!!.getQueryParameter("attention")); assertEquals("1", returned!!.getQueryParameter("unchanged"))
        assertNull(BackgroundCallbackDelivery.destination(context, run.id))
    }

    @Test fun onlyOneRunIsAdmittedAtATime() {
        val job = SyncAllJob(reviewed(), request())
        val latest = SyncAllRuns.latest.value?.id
        instrumentation.runOnMainSync {
            SyncAllRuns.start(context, job)
            assertTrue(runCatching { SyncAllRuns.start(context, job) }.exceptionOrNull() is PullAllBusy)
        }
        assertEquals(SyncAllRunState.COMPLETE, awaitRun(latest).state)
    }

    @Test fun movingAVaultKeepsItsApproval() {
        val vaults = reviewed(); val approval = store.approveLauncher(vaults, request())
        val source = vaults.first(); val moved = File(workspace, "Moved"); assertTrue(changed.renameTo(moved))
        store.relocate(changed.path, moved.path, source.plan.identity, source.plan.target.registration, "new", source.plan.credentialRevision, null, source.account)
        val after = store.launcher()!!
        assertEquals(approval.id, after.id); assertEquals(moved.path, after.vaults.first().plan.target.path)
        assertEquals("new", after.vaults.first().plan.target.registration); assertEquals(vaults.drop(1), after.vaults.drop(1))
    }
}
