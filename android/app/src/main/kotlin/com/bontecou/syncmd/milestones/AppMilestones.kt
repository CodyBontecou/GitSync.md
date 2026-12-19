package com.bontecou.syncmd.milestones

import android.app.Activity
import android.app.Application
import android.os.Bundle
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Anonymous setup counts (`docs/analytics/app-milestones.md`).
 *
 * - Records a name/label pair at most once per install, only while sharing is on.
 * - Until the region answer is known (or failed this launch), milestones wait in memory; then
 *   they are recorded if sharing is on and dropped otherwise, so nothing is kept before a
 *   decision in opt-in regions.
 * - Sends batches when onboarding changes step ([flush]), when the app goes to the background,
 *   and on the next launch ([start]). No retry loop, no background job.
 * - [logOnly] (debug builds): the batch goes to [log] (logcat tag `AppMilestones`) and [sender] is
 *   never called.
 *
 * All state is touched on one serial dispatcher; only the network calls leave it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AppMilestones(
    private val store: MilestoneStore,
    private val region: RegionSource,
    private val sender: MilestoneSender,
    private val versionName: String,
    private val logOnly: Boolean,
    private val log: (String) -> Unit = {},
    parentScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    serial: CoroutineDispatcher = Dispatchers.IO.limitedParallelism(1),
    private val io: CoroutineDispatcher = Dispatchers.IO,
) {
    private val scope = CoroutineScope(parentScope.coroutineContext + serial)

    private var loaded = false
    private var ledger = MilestoneLedger()
    private var storedRule: RegionRule? = null
    private var regionOverride: RegionRule? = null
    private var choice = SharingChoice.UNSET
    private var regionAttemptFinished = false
    private val unresolved = mutableListOf<Milestone>()
    private var flushing = false
    private var flushAgain = false

    private val _consent = MutableStateFlow<MilestoneConsent?>(null)

    /** Null until the stored state is loaded and the region rule is known or could not be fetched. */
    val consent: StateFlow<MilestoneConsent?> = _consent.asStateFlow()

    /** Application start: load, ask the region once, send what the last session left. */
    fun start(application: Application?): Job {
        application?.registerActivityLifecycleCallbacks(BackgroundFlush())
        return scope.launch {
            prepare()
            if (storedRule == null && regionOverride == null) {
                val answer = withContext(io) { region.fetch() }
                if (answer != null) {
                    storedRule = answer
                    persist()
                }
            }
            regionAttemptFinished = true
            resolve()
            flushNow()
        }
    }

    fun record(milestone: Milestone): Job = scope.launch {
        prepare()
        if (!isResolved()) {
            if (unresolved.none { it.key == milestone.key }) unresolved += milestone
        } else if (ledger.record(milestone, currentConsent().sharing)) {
            persist()
        }
    }

    fun flush(): Job = scope.launch { flushNow() }

    /** The welcome prompt's Allow, or the Settings switch turned on. */
    fun allow(): Job = setChoice(SharingChoice.ALLOWED)

    /** The welcome prompt's No thanks, or the Settings switch turned off: the queue is deleted at once. */
    fun decline(): Job = setChoice(SharingChoice.DECLINED)

    fun setSharing(enabled: Boolean): Job = if (enabled) allow() else decline()

    /**
     * Debug QA fixture only (`debug/QaFixtures`, `syncmd://qa-fixture/analytics`): forces the
     * region rule for this process and, with [reset], clears the choice, the recorded set and
     * the queue.
     */
    fun qaOverride(rule: RegionRule?, reset: Boolean): Job = scope.launch {
        prepare()
        if (reset) {
            choice = SharingChoice.UNSET
            ledger = MilestoneLedger()
            unresolved.clear()
            persist()
        }
        if (rule != null) regionOverride = rule
        resolve()
    }

    private fun setChoice(value: SharingChoice): Job = scope.launch {
        prepare()
        choice = value
        if (value == SharingChoice.DECLINED) {
            ledger.clearQueue()
            unresolved.clear()
        }
        persist()
        resolve()
    }

    private fun prepare() {
        if (!loaded) {
            loaded = true
            val state = store.load()
            storedRule = state.rule
            choice = state.choice
            ledger = MilestoneLedger(state.recorded, state.queue)
        }
        publish()
    }

    private fun isResolved(): Boolean = regionOverride != null || storedRule != null || regionAttemptFinished

    private fun currentConsent() = MilestoneConsent(regionOverride ?: storedRule, choice)

    /** Records what waited for the region answer, if sharing turned out to be on. */
    private fun resolve() {
        if (isResolved() && unresolved.isNotEmpty()) {
            val sharing = currentConsent().sharing
            var changed = false
            unresolved.forEach { changed = ledger.record(it, sharing) || changed }
            unresolved.clear()
            if (changed) persist()
        }
        publish()
    }

    private fun publish() {
        _consent.value = if (loaded && isResolved()) currentConsent() else null
    }

    private fun persist() {
        store.save(MilestoneState(storedRule, choice, ledger.recorded, ledger.queue))
    }

    private suspend fun flushNow() {
        prepare()
        if (flushing) {
            flushAgain = true
            return
        }
        flushing = true
        try {
            do {
                flushAgain = false
                while (sendNextBatch()) Unit
            } while (flushAgain)
        } finally {
            flushing = false
        }
    }

    /** Sends one batch. Returns true when the queue moved on and another batch may follow. */
    private suspend fun sendNextBatch(): Boolean {
        val basis = currentConsent().basis ?: return false
        val batch = ledger.nextBatch().takeIf { it.isNotEmpty() } ?: return false
        val status = if (logOnly) {
            // Debug builds log the exact body (with the unsanitized version) and never touch the network.
            log(MilestonePayload.json(basis, MilestonePayload.sanitizedVersion(versionName) ?: versionName, batch))
            204
        } else {
            val version = MilestonePayload.sanitizedVersion(versionName) ?: return false // A suffixed version is never sent.
            val body = MilestonePayload.json(basis, version, batch)
            withContext(io) { sender.post(body) }
        }
        if (!ledger.applyResult(batch, status)) return false
        persist()
        return true
    }

    /** Sends the queue when the last activity stops (the app went to the background). */
    private inner class BackgroundFlush : Application.ActivityLifecycleCallbacks {
        private var started = 0
        override fun onActivityStarted(activity: Activity) { started++ }
        override fun onActivityStopped(activity: Activity) {
            started = (started - 1).coerceAtLeast(0)
            if (started == 0 && !activity.isChangingConfigurations) flush()
        }
        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }

    companion object {
        /** QA reads logcat for this tag. */
        const val LOG_TAG = "AppMilestones"
    }
}

/**
 * The app's recorder, installed once by [com.bontecou.syncmd.SyncMdApplication]. Until then (unit
 * tests, previews) every call records and sends nothing.
 */
object Milestones {
    @Volatile var recorder: AppMilestones? = null
        private set
    @Volatile private var sampleRoot: String? = null

    /**
     * True from "Continue with GitHub" on the welcome screen until the person leaves the sign-in
     * screen: only that sign-in counts as `github_sign_in` / `token_sign_in` / `onboarding_done`.
     * In memory only; a sign-in started elsewhere never counts.
     */
    @Volatile var onboardingSignIn: Boolean = false

    fun install(recorder: AppMilestones, sampleRoot: java.io.File) {
        this.sampleRoot = runCatching { sampleRoot.canonicalPath }.getOrDefault(sampleRoot.absolutePath)
        this.recorder = recorder
    }

    fun record(milestone: Milestone) { recorder?.record(milestone) }

    fun record(milestones: List<Milestone>) { milestones.forEach(::record) }

    /** Onboarding moved to another step: record and send now. */
    fun step(milestones: List<Milestone>) { record(milestones); flush() }

    fun flush() { recorder?.flush() }

    /** The on-device demo vault (filesDir/sample-workspace) never counts as a first repository or sync. */
    fun isSample(path: String): Boolean {
        val root = sampleRoot ?: return false
        val canonical = runCatching { java.io.File(path).canonicalPath }.getOrDefault(path)
        return canonical == root || canonical.startsWith(root + java.io.File.separator)
    }

    /** A successful foreground pull or push in [path]. */
    fun synced(path: String, milestones: List<Milestone>) {
        if (path.isNotBlank() && !isSample(path)) record(milestones)
    }
}
