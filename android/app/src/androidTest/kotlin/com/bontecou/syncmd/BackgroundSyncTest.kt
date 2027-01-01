package com.bontecou.syncmd

import android.content.Context
import android.content.ContextWrapper
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.unit.Density
import androidx.lifecycle.ViewModelStore
import androidx.test.platform.app.InstrumentationRegistry
import androidx.work.*
import androidx.work.testing.TestListenableWorkerBuilder
import com.bontecou.syncmd.automation.PullAllCatalog
import com.bontecou.syncmd.background.*
import com.bontecou.syncmd.services.automation.*
import com.bontecou.syncmd.services.background.*
import com.bontecou.syncmd.services.git.*
import com.bontecou.syncmd.ui.screens.BackgroundSyncScreen
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.BackgroundSyncViewModel
import kotlinx.coroutines.*
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.transport.RefSpec
import org.junit.*
import org.junit.Assert.*
import java.io.File
import java.net.URI
import java.util.UUID

class BackgroundSyncTest {
    @get:Rule val compose = createAndroidComposeRule<androidx.activity.ComponentActivity>()
    private val app get() = InstrumentationRegistry.getInstrumentation().targetContext
    private lateinit var prefix: String; private lateinit var workspace: File; private lateinit var root: File; private lateinit var bare: File; private lateinit var seed: File
    private lateinit var host: Context; private lateinit var store: BackgroundSyncStore; private lateinit var backend: BackgroundSyncBackend
    private var blocker: BackgroundSyncBlocker? = null
    private var conditions = BackgroundConditions(true, true, true); private var revision = "fixture-connection-1"
    private var account = "fixture-account-1"
    private val shown = mutableStateOf<BackgroundSyncViewModel?>(null); private val dark = mutableStateOf(false)
    private val models = mutableListOf<BackgroundSyncViewModel>(); private var schedules = 0; private var requests = 0; private var stops = 0
    @Before fun setup() {
        prefix = "background-native-${UUID.randomUUID()}-"; workspace = File(app.filesDir, prefix).canonicalFile.apply { mkdir() }
        // applicationContext is the fixture too, so the worker's run history and the global "Only when" switches stay prefixed.
        host = object : ContextWrapper(app) {
            override fun getSharedPreferences(name: String, mode: Int) = app.getSharedPreferences(prefix + name, mode)
            override fun getApplicationContext(): Context = this
        }
        bare = File(workspace, "remote.git"); seed = File(workspace, "seed"); root = File(workspace, "Notes")
        Git.init().setDirectory(bare).setBare(true).setInitialBranch("main").call().close()
        Git.init().setDirectory(seed).setInitialBranch("main").call().close()
        commit(seed, "Initial"); publish(); Git.cloneRepository().setDirectory(root).setURI(bare.toURI().toString()).call().close()
        check(host.getSharedPreferences("sync_md_prefs", 0).edit().putInt("repository_count", 1).putString("repo_0_name", "東京 — Background notes")
            .putString("repo_0_path", root.path).putLong("repo_0_date", 17).commit())
        val catalog = PullAllCatalog(host)
        val actions = RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(), { "Fixture" to "fixture@example.invalid" }, catalog::requireCurrent, credentialRevision = { revision })
        store = BackgroundSyncStore(host)
        backend = BackgroundSyncBackend(store, catalog, actions, { conditions }, { url -> require(File(URI(url)).canonicalFile == bare) }, { account })
        compose.setContent {
            val density = LocalDensity.current
            CompositionLocalProvider(LocalDensity provides Density(density.density, if (dark.value) 1.6f else 1f)) {
                SyncMdTheme(darkTheme = dark.value) { shown.value?.let { BackgroundSyncScreen(it, onBack = {}, readBlocker = { blocker }) } }
            }
        }
    }
    @After fun cleanup() {
        compose.runOnIdle { shown.value = null; models.forEach { ViewModelStore().apply { put("fixture", it); clear() } } }
        workspace.deleteRecursively(); listOf("sync_md_prefs", "background_sync", "background_runs", "background_sync_globals", "background_sync_guard").forEach { app.deleteSharedPreferences(prefix + it) }
    }
    private fun commit(folder: File, text: String) = Git.open(folder).use { git ->
        File(folder, "note.md").writeText(text); git.add().addFilepattern(".").call()
        git.commit().setMessage(text).setAuthor("Fixture", "fixture@example.invalid").setCommitter("Fixture", "fixture@example.invalid").call().name
    }
    private fun publish() = Git.open(seed).use { it.push().setRemote(bare.toURI().toString()).setRefSpecs(RefSpec("refs/heads/main:refs/heads/main")).call() }
    private fun head(folder: File = root) = Git.open(folder).use { it.repository.resolve("HEAD").name }
    private suspend fun include(wifi: Boolean = false, power: Boolean = false) {
        backend.include(backend.review(backend.targets().single()), store.read().generation, wifi, power)
    }
    private fun model(): BackgroundSyncViewModel {
        lateinit var model: BackgroundSyncViewModel
        compose.runOnIdle { model = BackgroundSyncViewModel(backend, { schedules++ }, { requests++ }, { stops++ }, defaults = BackgroundConditionDefaults(host)); models += model; shown.value = model }
        ready(model); return model
    }
    private fun ready(model: BackgroundSyncViewModel) { compose.waitUntil(10_000) { model.state.value.ready && !model.state.value.busy } }
    private fun scroll(tag: String) { compose.onNodeWithTag(tag).performScrollTo() }
    private fun capture(name: String) {
        compose.waitForIdle(); androidx.test.uiautomator.UiDevice.getInstance(InstrumentationRegistry.getInstrumentation()).waitForIdle()
        val folder = File(app.filesDir, "parity-evidence").apply { mkdirs() }
        File(folder, name).outputStream().use { requireNotNull(InstrumentationRegistry.getInstrumentation().uiAutomation.takeScreenshot()).compress(android.graphics.Bitmap.CompressFormat.PNG, 100, it) }
    }
    @Test fun consentRoundTripsWithoutEnablingEitherModeAndStaleEditorsCannotReplaceIt() = runBlocking<Unit> {
        assertFalse(store.read().active); include(true, true)
        val snapshot = store.read(); assertFalse(snapshot.pull); assertFalse(snapshot.push)
        assertEquals(snapshot, BackgroundSyncStore(host).read())
        assertTrue(snapshot.policies.values.single().wifiOnly); assertTrue(snapshot.policies.values.single().externalPowerOnly)
        backend.modes(true, false, snapshot.generation)
        assertTrue(runCatching { backend.modes(false, true, snapshot.generation) }.isFailure)
        assertTrue(store.read().pull); assertFalse(store.read().push)
    }
    @Test fun changedConnectionRejectsAnEnrollmentReviewedBeforeTheChange() = runBlocking<Unit> {
        val plan = backend.review(backend.targets().single()); revision = "fixture-connection-2"
        assertTrue(runCatching { backend.include(plan, store.read().generation, false, false) }.isFailure)
        revision = "fixture-connection-1"; account = "fixture-account-2"
        assertTrue(runCatching { backend.include(plan, store.read().generation, false, false) }.isFailure)
        assertTrue(store.read().policies.isEmpty()); assertFalse(store.read().active)
    }
    @Test fun actualWorkerPullsAndPublishesOnlyWithTheRespectivePersistedConsent() = runBlocking<Unit> {
        include(); backend.modes(true, false, store.read().generation)
        val incoming = commit(seed, "Native incoming"); publish()
        val factory = object : WorkerFactory() {
            override fun createWorker(context: Context, name: String, parameters: WorkerParameters): ListenableWorker? =
                if (name == BackgroundSyncWorker::class.java.name) BackgroundSyncWorker(context, parameters, backend) else null
        }
        fun worker() = TestListenableWorkerBuilder.from(host, BackgroundSyncWorker::class.java).setWorkerFactory(factory).build()
        assertEquals(ListenableWorker.Result.success(), worker().doWork()); assertEquals(incoming, head())
        val history = BackgroundRunHistory(host)
        history.runs().first().vaults.single().let { assertEquals(BackgroundHealthKind.UPDATED, it.kind); assertTrue(it.pulled > 0); assertFalse(it.pushed) }
        File(root, "note.md").writeText("Approved native draft")
        backend.modes(false, true, store.read().generation)
        assertEquals(ListenableWorker.Result.success(), worker().doWork()); assertEquals(head(), head(bare)); assertNotEquals(incoming, head())
        history.runs().first().vaults.single().let { assertTrue(it.pushed); assertEquals(0, it.pulled) }
        val published = head(); backend.modes(false, false, store.read().generation)
        File(root, "note.md").writeText("New unconsented draft")
        assertEquals(ListenableWorker.Result.success(), worker().doWork()); assertEquals(published, head(bare)); assertEquals(published, head())
        // An inactive pass does nothing, so it records nothing either.
        assertEquals(2, history.runs().size)
    }
    @Test fun passReportsPulledOnlyWhenItFastForwardedToRemoteCommits() = runBlocking<Unit> {
        include(); backend.modes(true, false, store.read().generation)
        val incoming = commit(seed, "Pulled by the pass"); publish()
        backend.run().single().let { assertTrue(it.pulled); assertEquals(BackgroundHealthKind.UPDATED, it.health.kind); assertEquals(incoming, it.health.head) }
        assertEquals(incoming, head())
        backend.run().single().let { assertFalse(it.pulled); assertEquals(BackgroundHealthKind.UP_TO_DATE, it.health.kind) }
        backend.modes(false, true, store.read().generation); File(root, "note.md").writeText("Published, not pulled")
        backend.run().single().let { assertFalse(it.pulled); assertEquals(head(), head(bare)) }
    }
    @Test fun conditionsAndExclusionAreRecheckedBeforeARealNativeCommit() = runBlocking<Unit> {
        include(true, true); backend.modes(false, true, store.read().generation)
        File(root, "note.md").writeText("Wait for power"); val before = head(); val index = File(root, ".git/index").readBytes()
        conditions = BackgroundConditions(true, true, false)
        assertEquals(BackgroundHealthKind.WAIT_POWER, backend.run().single().health.kind)
        backend.exclude(root.path, store.read().generation); conditions = BackgroundConditions(true, true, true)
        assertTrue(backend.run().isEmpty()); assertEquals(before, head()); assertArrayEquals(index, File(root, ".git/index").readBytes())
    }
    /** A second included vault; its folder isn't needed because only settings are read. */
    private fun addSecondVault(wifi: Boolean, power: Boolean = false): String {
        val path = File(workspace, "Media").path
        store.configure(store.read().generation) { state ->
            val first = state.policies.values.single()
            state.copy(policies = state.policies + (path to first.copy(id = UUID.randomUUID().toString(), target = PullAllTarget(path, "Media"), wifiOnly = wifi, externalPowerOnly = power)))
        }
        return path
    }
    @Test fun differingVaultRulesCarryOverAndTheGlobalSwitchShowsMixedThenSetsEveryVault() = runBlocking<Unit> {
        include(); val media = addSecondVault(wifi = true, power = true); val before = store.read()
        val model = model()
        assertEquals("Opening the screen must not rewrite existing rules", before, store.read()); assertEquals(0, schedules)
        assertNull(model.state.value.wifiOnly); assertNull(model.state.value.chargingOnly)
        val indeterminate = SemanticsMatcher.expectValue(androidx.compose.ui.semantics.SemanticsProperties.ToggleableState, androidx.compose.ui.state.ToggleableState.Indeterminate)
        compose.onNodeWithTag("background-wifi").performScrollTo().assert(indeterminate).assertTextContains("On for some vaults")
        // A mixed switch turns on for every vault, and leaves the other rule as each vault has it.
        compose.onNodeWithTag("background-wifi").performClick(); ready(model)
        compose.onNodeWithTag("background-wifi").assertIsOn(); compose.onNodeWithTag("background-power").performScrollTo().assert(indeterminate)
        assertTrue(store.read().policies.values.all { it.wifiOnly })
        assertFalse(store.read().policies.getValue(root.path).externalPowerOnly); assertTrue(store.read().policies.getValue(media).externalPowerOnly)
        compose.onNodeWithTag("background-wifi").performScrollTo().performClick(); ready(model)
        compose.onNodeWithTag("background-wifi").assertIsOff(); assertTrue(store.read().policies.values.none { it.wifiOnly })
        // Excluded vaults don't count, and an excluded vault comes back with its own rules.
        backend.vaultConditions(root.path, true, null, store.read().generation)
        backend.exclude(root.path, store.read().generation); compose.runOnIdle { model.reload() }; compose.waitUntil(10_000) { model.state.value.wifiOnly == false }
        assertEquals(true, model.state.value.chargingOnly); ready(model)
        compose.runOnIdle { model.review(model.state.value.rows.first { it.target.path == root.path }) }
        compose.waitUntil(10_000) { model.state.value.review != null && !model.state.value.busy }
        assertEquals(BackgroundConditionDefaults.Values(true, false), model.state.value.reviewRules)
    }
    @Test fun vaultSettingsChangeOnlyThatVaultsRules() = runBlocking<Unit> {
        lateinit var model: com.bontecou.syncmd.ui.viewmodels.VaultSettingsViewModel
        val owner = ViewModelStore()
        try {
            compose.runOnIdle {
                model = com.bontecou.syncmd.ui.viewmodels.VaultSettingsViewModel(host, com.bontecou.syncmd.storage.VaultPreferences(host, backend),
                    com.bontecou.syncmd.diagnostics.AppDiagnostics(File(workspace, "diagnostics")), store)
                owner.put("vault", model); model.open(root.path)
            }
            fun rules(wifi: Boolean, power: Boolean) = compose.waitUntil(10_000) {
                model.state.value.run { !busy && rules == BackgroundConditionDefaults.Values(wifi, power) }
            }
            rules(wifi = false, power = false)
            // Picked before the first inclusion, as on iOS: nothing is included yet, and the inclusion starts with it.
            compose.runOnIdle { model.setWifiOnly(true) }; rules(wifi = true, power = false)
            assertNull(model.state.value.error); assertTrue(store.read().policies.isEmpty())
            assertEquals(BackgroundConditionDefaults.Values(true, false), BackgroundConditionDefaults(host).forVault(root.path, store))
            compose.runOnIdle { model.setIncluded(true) }; compose.waitUntil(10_000) { model.state.value.review != null && !model.state.value.busy }
            compose.runOnIdle { model.include() }; compose.waitUntil(10_000) { !model.state.value.busy && store.read().policies[root.path]?.included == true }
            store.read().policies.getValue(root.path).let { assertTrue(it.wifiOnly); assertFalse(it.externalPowerOnly) }
            compose.runOnIdle { model.setWifiOnly(false) }; rules(wifi = false, power = false)
            val media = addSecondVault(wifi = false)
            compose.runOnIdle { model.setWifiOnly(true) }; rules(wifi = true, power = false)
            compose.runOnIdle { model.setChargingOnly(true) }; rules(wifi = true, power = true)
            assertNull(model.state.value.error)
            store.read().policies.getValue(media).let { assertFalse(it.wifiOnly); assertFalse(it.externalPowerOnly) }
            // Excluding and changing a rule keeps the vault excluded.
            compose.runOnIdle { model.setIncluded(false) }; compose.waitUntil(10_000) { !model.state.value.busy && store.read().policies.getValue(root.path).included.not() }
            compose.runOnIdle { model.setWifiOnly(false) }; rules(wifi = false, power = true)
            assertFalse(store.read().policies.getValue(root.path).included)
        } finally { compose.runOnIdle { owner.clear() } }
    }
    @Test fun theGlobalSwitchReplacesARulePickedBeforeTheFirstInclusion() {
        val defaults = BackgroundConditionDefaults(host)
        defaults.choose(root.path, true, true)
        assertEquals(BackgroundConditionDefaults.Values(true, true), defaults.forVault(root.path, store))
        val model = model(); compose.runOnIdle { model.conditions(wifiOnly = false) }; ready(model)
        assertEquals(BackgroundConditionDefaults.Values(false, true), defaults.forVault(root.path, store))
    }
    @Test fun periodicWorkWaitsForWifiOrChargingOnlyWhenEveryIncludedVaultDoes() = runBlocking<Unit> {
        include(wifi = true, power = true); backend.modes(true, false, store.read().generation)
        BackgroundSyncJobs.periodicConstraints(store.read()).let {
            val request = requireNotNull(it.requiredNetworkRequest)
            assertTrue(request.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI))
            assertFalse("A VPN over Wi-Fi must still count", request.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_VPN))
            assertTrue(it.requiresCharging())
        }
        val media = addSecondVault(wifi = false)
        BackgroundSyncJobs.periodicConstraints(store.read()).let {
            assertNull(it.requiredNetworkRequest); assertEquals(NetworkType.CONNECTED, it.requiredNetworkType); assertFalse(it.requiresCharging())
        }
        backend.exclude(media, store.read().generation)
        assertNotNull(BackgroundSyncJobs.periodicConstraints(store.read()).requiredNetworkRequest)
    }
    /** What a process that died during an automatic run leaves for the next start. */
    private fun crashDuringRun() {
        store.guard.begin(root.path)
        assertNotNull(store.guard.processStarted({ PreviousExit.Reason(android.app.ApplicationExitInfo.REASON_CRASH) }) { store.read().active })
    }
    private fun worker() = TestListenableWorkerBuilder.from(host, BackgroundSyncWorker::class.java).setWorkerFactory(object : WorkerFactory() {
        override fun createWorker(context: Context, name: String, parameters: WorkerParameters): ListenableWorker? =
            if (name == BackgroundSyncWorker::class.java.name) BackgroundSyncWorker(context, parameters, backend) else null
    }).build()
    @Test fun aCrashPausesAutomaticRunsUntilResumedAndKeepsSettingsAndManualSync() = runBlocking<Unit> {
        include(wifi = true); backend.modes(true, false, store.read().generation)
        val incoming = commit(seed, "Waits for resume"); publish(); val before = head(); val settings = store.read()
        crashDuringRun()
        assertEquals(ListenableWorker.Result.success(), worker().doWork())
        assertEquals("A paused pass must not touch the vault", before, head()); assertEquals(settings, store.read())
        assertTrue(BackgroundRunHistory(host).runs().isEmpty())
        val model = model()
        compose.onNodeWithTag("background-paused").assertIsDisplayed(); compose.onNodeWithTag("background-run").assertIsNotEnabled()
        // Manual sync still works.
        val catalog = PullAllCatalog(host); val target = catalog.snapshot().single()
        val actions = RepositoryActionRunner(LocalDiffRepository(), LocalPullRepository(), LocalRemoteRepository(), { "Fixture" to "fixture@example.invalid" }, catalog::requireCurrent, credentialRevision = { revision })
        assertEquals(RepositoryActionOutcome.PULLED, actions.run(actions.review(target), RepositoryAction.PULL) {}.outcome); assertEquals(incoming, head())
        assertNotNull(store.guard.pause())
        compose.onNodeWithTag("background-resume").performClick(); ready(model)
        compose.onAllNodesWithTag("background-paused").assertCountEquals(0); compose.onNodeWithTag("background-run").assertIsEnabled()
        assertNull(store.guard.pause()); assertEquals(1, schedules); assertEquals("Resuming runs a pass now", 1, requests); assertEquals(settings, store.read())
        val next = commit(seed, "After resume"); publish()
        assertEquals(ListenableWorker.Result.success(), worker().doWork()); assertEquals(next, head())
        assertTrue("A finished run leaves no marker", host.getSharedPreferences("background_sync_guard", 0).all.isEmpty())
    }
    @Test fun turningBackgroundSyncOffLiftsThePause() = runBlocking<Unit> {
        include(); backend.modes(true, false, store.read().generation); crashDuringRun()
        backend.conditions(true, null, store.read().generation); assertNotNull("Other settings keep the pause", store.guard.pause())
        backend.modes(false, false, store.read().generation); assertNull(store.guard.pause())
    }
    @Test fun theSystemsOwnExitRecordDecidesForThisProcess() {
        val marker = AutomaticRunMarker(root.path, System.currentTimeMillis(), android.os.Process.myPid(), BuildConfig.VERSION_CODE, 0)
        // This process is alive, so it has no exit record after the marker.
        assertEquals(if (android.os.Build.VERSION.SDK_INT >= 30) PreviousExit.Unrecorded else PreviousExit.Unsupported, AutomaticSyncGuard.previousExit(app, marker))
    }
    @Test fun aSystemBlockerIsNamedOnlyWhileBackgroundSyncIsOnAndReadAgainOnResume() = runBlocking<Unit> {
        include(); blocker = BackgroundSyncBlocker.BATTERY_SAVER
        val model = model()
        compose.onAllNodesWithTag("background-blocked").assertCountEquals(0)
        compose.onNodeWithTag("background-pull").performScrollTo().performClick(); ready(model)
        val settings = store.read()
        fun resume(next: BackgroundSyncBlocker?) {
            compose.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.STARTED); blocker = next
            compose.activityRule.scenario.moveToState(androidx.lifecycle.Lifecycle.State.RESUMED); compose.waitForIdle(); ready(model)
        }
        BackgroundSyncBlocker.entries.forEach {
            resume(it); scroll("background-blocked")
            compose.onNodeWithText(app.getString(it.title)).assertIsDisplayed()
            compose.onNodeWithText(app.getString(it.detail)).assertExists()
            compose.onNodeWithTag("background-open-system-settings").performScrollTo().assertIsDisplayed().assertHasClickAction()
            compose.onNodeWithTag("background-run").assertIsEnabled()
        }
        resume(null); compose.onAllNodesWithTag("background-blocked").assertCountEquals(0)
        assertEquals("The note changes no setting", settings, store.read()); assertEquals("Only the switch rescheduled", 1, schedules)
    }
    @Test fun openSettingsGoesToTheBlockersOwnScreenAndFallsBackToAppDetails() {
        fun opened(blocker: BackgroundSyncBlocker, vararg missing: String): List<android.content.Intent> {
            val started = mutableListOf<android.content.Intent>()
            blocker.openSettings(object : ContextWrapper(app) {
                override fun startActivity(intent: android.content.Intent) {
                    started += intent; if (intent.action in missing) throw android.content.ActivityNotFoundException()
                }
            })
            return started
        }
        val details = android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS
        val saver = android.provider.Settings.ACTION_BATTERY_SAVER_SETTINGS
        val data = android.provider.Settings.ACTION_IGNORE_BACKGROUND_DATA_RESTRICTIONS_SETTINGS
        val own = "package:${app.packageName}"
        opened(BackgroundSyncBlocker.BACKGROUND_RESTRICTED).single().let { assertEquals(details, it.action); assertEquals(own, it.dataString) }
        assertEquals(saver, opened(BackgroundSyncBlocker.BATTERY_SAVER).single().action)
        opened(BackgroundSyncBlocker.DATA_SAVER).single().let { assertEquals(data, it.action); assertEquals(own, it.dataString) }
        opened(BackgroundSyncBlocker.BATTERY_SAVER, saver).let { assertEquals(listOf(saver, details), it.map { i -> i.action }); assertEquals(own, it.last().dataString) }
        assertEquals(listOf(data, details), opened(BackgroundSyncBlocker.DATA_SAVER, data).map { it.action })
        // A device without either screen: nothing opens and nothing crashes.
        assertEquals(2, opened(BackgroundSyncBlocker.DATA_SAVER, data, details).size)
    }
    @Test fun corruptSettingsFailClosedAndOnlyTheirExactConfirmedVersionCanBeReset() = runBlocking<Unit> {
        include(); val before = head(); val prefs = host.getSharedPreferences("background_sync", 0)
        check(prefs.edit().putInt("state", 5).commit()); assertTrue(runCatching { backend.run() }.isFailure)
        val version = requireNotNull(store.recoveryVersion()); check(prefs.edit().putString("state", "5").commit())
        assertTrue(runCatching { store.resetCorrupt(version) }.isFailure)
        store.resetCorrupt(requireNotNull(store.recoveryVersion())); assertFalse(store.read().active); assertTrue(store.read().policies.isEmpty())
        assertTrue(runCatching { store.resetCorrupt(version) }.isFailure); assertEquals(before, head()); assertEquals(1, backend.targets().size)
    }
    @Test fun nativePublishingRequiresConfirmationAndReviewedInclusionRetainsItsPolicies() {
        val model = model(); scroll("background-push"); compose.onNodeWithTag("background-push").performClick()
        compose.onNodeWithText("Cancel", substring = false).performClick(); assertFalse(store.read().push); assertEquals(0, schedules)
        compose.runOnIdle { dark.value = true }; scroll("background-push"); compose.onNodeWithTag("background-push").performClick()
        compose.onNodeWithTag("background-confirm-push").assertIsDisplayed(); capture("background-publish-dark-xl.png")
        compose.onNodeWithTag("background-confirm-push").performClick(); ready(model); assertTrue(store.read().push)
        // "Only when" set before any vault is included: the reviewed inclusion starts with it.
        compose.onNodeWithTag("background-wifi").performScrollTo().performClick(); ready(model)
        compose.onNodeWithTag("background-power").performScrollTo().performClick(); ready(model)
        compose.onNodeWithTag("background-wifi").assertIsOn(); compose.onNodeWithTag("background-power").assertIsOn()
        assertTrue(store.read().policies.isEmpty())
        scroll("background-include-${root.path}"); compose.onNodeWithTag("background-include-${root.path}").assertIsOff().performClick()
        compose.waitUntil(10_000) { model.state.value.review != null && !model.state.value.busy }
        compose.onNodeWithTag("background-confirm-include").assertIsDisplayed(); capture("background-review-dark-xl.png")
        compose.onNodeWithTag("background-confirm-include").performClick(); ready(model)
        assertTrue(store.read().active); assertTrue(store.read().policies.values.single().wifiOnly); assertTrue(store.read().policies.values.single().externalPowerOnly)
        compose.onNodeWithTag("background-run").performClick(); ready(model); assertEquals(1, requests)
        // The same include switch turns inclusion back off.
        scroll("background-include-${root.path}"); compose.onNodeWithTag("background-include-${root.path}").assertIsOn().performClick(); ready(model)
        compose.onNodeWithTag("background-include-${root.path}").assertIsOff()
        assertFalse(store.read().active); assertFalse(store.read().policies.values.single().included)
        // publish, Wi-Fi, charging, include, exclude
        assertEquals(5, schedules)
    }
    @Test fun nativeCorruptStoreResetSupportsCancelAndKeepsRepositoryDataAtLargeText() {
        val before = head(); check(host.getSharedPreferences("background_sync", 0).edit().putString("state", "broken").commit())
        compose.runOnIdle { dark.value = true }; val model = model()
        scroll("background-reset"); compose.onNodeWithTag("background-reset").performClick()
        compose.onNodeWithText("Cancel", substring = false).performClick(); assertNotNull(store.recoveryVersion())
        scroll("background-reset"); compose.onNodeWithTag("background-reset").performClick()
        compose.onNodeWithTag("background-confirm-reset").assertIsDisplayed(); capture("background-reset-dark-xl.png")
        compose.onNodeWithTag("background-confirm-reset").performClick(); ready(model)
        assertNull(store.recoveryVersion()); assertFalse(store.read().active); assertEquals(before, head()); assertEquals(1, backend.targets().size)
    }
    @Test fun nativeResetConfirmationCannotAuthorizeAReplacementUnreadableSettingsVersion() {
        val before=head(); val note=File(root,"note.md").readBytes(); val index=File(root,".git/index").readBytes(); val config=File(root,".git/config").readBytes()
        val prefs=host.getSharedPreferences("background_sync",0)
        check(prefs.edit().putString("state","owned first unreadable settings").commit())
        val model=model(); val first=requireNotNull(model.state.value.recovery)
        scroll("background-reset");compose.onNodeWithTag("background-reset").performClick()
        compose.onNodeWithTag("background-confirm-reset").assertIsDisplayed()
        check(prefs.edit().putInt("state",5).commit());compose.runOnIdle { model.reload() };ready(model)
        val replacement=requireNotNull(model.state.value.recovery);assertNotEquals(first,replacement)
        compose.onNodeWithTag("background-confirm-reset").performClick();ready(model)
        assertEquals("An old confirmation reset replacement settings",replacement,store.recoveryVersion())
        assertTrue(model.state.value.failed)
        assertEquals(before,head());assertArrayEquals(note,File(root,"note.md").readBytes());assertArrayEquals(index,File(root,".git/index").readBytes());assertArrayEquals(config,File(root,".git/config").readBytes())
        scroll("background-reset");compose.onNodeWithTag("background-reset").performClick()
        compose.onNodeWithTag("background-confirm-reset").performClick();ready(model)
        assertNull(store.recoveryVersion());assertFalse(store.read().active);assertTrue(store.read().policies.isEmpty())
        assertEquals(before,head());assertArrayEquals(note,File(root,"note.md").readBytes())
    }

}
