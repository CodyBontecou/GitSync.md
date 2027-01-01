package com.bontecou.syncmd

import android.app.Application
import dagger.hilt.android.HiltAndroidApp
import kotlinx.coroutines.launch

/**
 * GitSync.md application class with Hilt support.
 */
@HiltAndroidApp
class SyncMdApplication : Application() {
    private var automationLocales: String? = null
    @javax.inject.Inject lateinit var sshTrust: com.bontecou.syncmd.security.SshHostKeyStore
    @javax.inject.Inject lateinit var lfsEndpoints: com.bontecou.syncmd.security.LfsEndpointStore
    @javax.inject.Inject lateinit var diagnostics: com.bontecou.syncmd.diagnostics.AppDiagnostics
    @javax.inject.Inject lateinit var appUnlock: com.bontecou.syncmd.billing.AppUnlock
    @javax.inject.Inject lateinit var offlineReplay: com.bontecou.syncmd.sync.OfflineReplay
    @javax.inject.Inject lateinit var connectivity: com.bontecou.syncmd.services.ConnectivityMonitor
    override fun onCreate() {
        super.onCreate()
        automationLocales = resources.configuration.locales.toLanguageTags()
        com.bontecou.syncmd.services.diagnostics.Diagnostics.install(diagnostics.store::append)
        kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.IO).launchStartupDiagnostics()
        val locations = com.bontecou.syncmd.storage.RepositoryLocations(this)
        com.bontecou.syncmd.services.git.RepositoryOperationCoordinator.installAccessCheck(locations::requireRepositoryAccess)
        val publications = com.bontecou.syncmd.storage.AndroidFolderPublications.privateStore(this)
        com.bontecou.syncmd.services.publication.FolderPublicationGate.install(publications::requireAvailable)
        com.bontecou.syncmd.services.git.SshTrust.install(sshTrust::verify)
        com.bontecou.syncmd.services.git.lfs.LfsEndpointTrust.install(lfsEndpoints::verify, lfsEndpoints::headers, lfsEndpoints::verifySshHttp)
        com.bontecou.syncmd.review.ReviewPrompts.install(com.bontecou.syncmd.review.ReviewPrompts(
            com.bontecou.syncmd.review.ReviewPromptPolicy(com.bontecou.syncmd.review.PrefsReviewPromptStore(this)),
            BuildConfig.VERSION_NAME))
        // Before ready: the workers wait for it, so the run that crashed can't restart ahead of the pause.
        runCatching { pauseAutomaticSyncAfterCrash() }
        com.bontecou.syncmd.push.PushRuntime.ready.complete(Unit)
        offlineReplay.start(kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.IO), connectivity)
        installMilestones()
        // Installs that already hold vaults when the paywall arrives stay unlocked.
        val savedCount = getSharedPreferences("sync_md_prefs", MODE_PRIVATE).all["repository_count"]
        appUnlock.start(hasExistingVaults = savedCount != null && savedCount != 0)
        kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.IO).launch {
            com.bontecou.syncmd.automation.AutomationLocaleJobs.enqueue(this@SyncMdApplication)
            runCatching { com.bontecou.syncmd.push.PushSyncJobs.maintain(this@SyncMdApplication) }
            runCatching { com.bontecou.syncmd.background.BackgroundSyncJobs.schedule(this@SyncMdApplication) }
        }
    }

    private fun pauseAutomaticSyncAfterCrash() {
        val store = com.bontecou.syncmd.background.BackgroundSyncStore(this)
        val crashed = store.guard.processStarted({ com.bontecou.syncmd.background.AutomaticSyncGuard.previousExit(this, it) }) {
            runCatching { store.read().active }.getOrDefault(false) ||
                runCatching { com.bontecou.syncmd.push.PushStateStore(this).read().enabled }.getOrDefault(false)
        } ?: return
        com.bontecou.syncmd.services.diagnostics.Diagnostics.record(com.bontecou.syncmd.services.diagnostics.DiagnosticOperation.APP,
            com.bontecou.syncmd.services.diagnostics.DiagnosticOutcome.STOPPED, com.bontecou.syncmd.services.diagnostics.DiagnosticReason.UNKNOWN,
            vault = com.bontecou.syncmd.services.diagnostics.Diagnostics.vaultKey(crashed.vault), background = true)
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        val locales = newConfig.locales.toLanguageTags()
        if (automationLocales != locales) {
            automationLocales = locales
            com.bontecou.syncmd.automation.AutomationLocaleJobs.enqueue(this, changed = true)
        }
    }

    /**
     * Anonymous setup counts (docs/analytics/app-milestones.md). Debug builds only log the batch
     * (logcat tag AppMilestones) and never post.
     */
    private fun installMilestones() {
        val recorder = com.bontecou.syncmd.milestones.AppMilestones(
            store = com.bontecou.syncmd.milestones.FileMilestoneStore(
                java.io.File(noBackupFilesDir, com.bontecou.syncmd.milestones.FileMilestoneStore.FILE_NAME)),
            region = com.bontecou.syncmd.milestones.HttpsRegionSource(),
            sender = com.bontecou.syncmd.milestones.HttpsMilestoneSender(),
            versionName = BuildConfig.VERSION_NAME,
            logOnly = BuildConfig.DEBUG,
            log = { android.util.Log.i(com.bontecou.syncmd.milestones.AppMilestones.LOG_TAG, "Not sent (debug build): $it") },
        )
        com.bontecou.syncmd.milestones.Milestones.install(recorder, java.io.File(filesDir, "sample-workspace"))
        recorder.start(this)
    }

    private fun kotlinx.coroutines.CoroutineScope.launchStartupDiagnostics() = launch {
        com.bontecou.syncmd.services.diagnostics.Diagnostics.record(
            com.bontecou.syncmd.services.diagnostics.DiagnosticOperation.APP,
            com.bontecou.syncmd.services.diagnostics.DiagnosticOutcome.COMPLETED)
    }
}
