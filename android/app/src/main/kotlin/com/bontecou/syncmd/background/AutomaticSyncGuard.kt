package com.bontecou.syncmd.background

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Process
import android.provider.Settings
import com.bontecou.syncmd.BuildConfig
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.util.UUID

/** An automatic run that was working on [vault]. Left over at process start, it means the process died mid-run. */
data class AutomaticRunMarker(val vault: String, val startedAt: Long, val pid: Int, val version: Int, val boot: Int)

/** Automatic sync is paused since [at]. [announce] is true until the person has seen the notice. */
data class AutomaticSyncPause(val vault: String, val at: Long, val announce: Boolean)

/** How the process that left a marker behind ended. */
sealed interface PreviousExit {
    /** An [ApplicationExitInfo] reason (API 30+). */
    data class Reason(val reason: Int) : PreviousExit
    /** API 30+ has no record of it, as after a reboot. */
    data object Unrecorded : PreviousExit
    /** Before API 30 the system doesn't say. */
    data object Unsupported : PreviousExit
}

interface AutomaticSyncGuardStore {
    fun read(): Map<String, String>
    /** Saves before returning, so the values survive a crash right after. Null removes a key. */
    fun write(values: Map<String, String?>): Boolean
}

private class PrefsAutomaticSyncGuardStore(context: Context) : AutomaticSyncGuardStore {
    private val prefs = context.getSharedPreferences("background_sync_guard", Context.MODE_PRIVATE)
    override fun read() = prefs.all.mapNotNull { (key, value) -> (value as? String)?.let { key to it } }.toMap()
    override fun write(values: Map<String, String?>): Boolean {
        val edit = prefs.edit()
        values.forEach { (key, value) -> if (value == null) edit.remove(key) else edit.putString(key, value) }
        return edit.commit()
    }
}

/**
 * Crash-loop guard for automatic sync, as on iOS (`PremiumRuntime`). Each automatic run holds a saved marker; when
 * the process dies during one, the next start pauses automatic sync until the person resumes it, turns Background
 * Sync off or installs another version of the app (which may have the fix). Settings and manual sync aren't touched.
 */
class AutomaticSyncGuard(private val store: AutomaticSyncGuardStore, private val version: Int, private val pid: Int,
    private val boot: () -> Int, private val now: () -> Long = System::currentTimeMillis) {
    constructor(context: Context) : this(PrefsAutomaticSyncGuardStore(context), BuildConfig.VERSION_CODE, Process.myPid(),
        { Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, 0) })

    fun pause(): AutomaticSyncPause? = synchronized(lock) { store.read()[PAUSE]?.let(::decodePause)?.second }

    /** Holds a marker for [vault] while [work] runs. */
    suspend fun during(vault: String, work: suspend () -> Unit) = coroutineScope {
        val run = begin(vault)
        // A stopped worker can stay in blocking Git work until the system kills the process. That is not a crash,
        // so the marker goes as soon as the run is cancelled, without waiting for the work to return.
        val cancelled = launch(start = CoroutineStart.UNDISPATCHED) { try { awaitCancellation() } finally { end(run) } }
        try { work() } finally { end(run); cancelled.cancel() }
    }

    internal fun begin(vault: String): String = synchronized(lock) {
        val run = RUN + UUID.randomUUID()
        store.write(mapOf(run to listOf(now(), pid, version, boot(), vault).joinToString("\n")))
        run
    }
    private fun end(run: String) = synchronized(lock) { if (run in store.read()) store.write(mapOf(run to null)) }

    /**
     * Call once per process, before any automatic run can start. Returns the run that caused a new pause, if any.
     * [automaticOn] is false when nothing syncs automatically any more, so there is nothing to pause.
     */
    fun processStarted(previousExit: (AutomaticRunMarker) -> PreviousExit, automaticOn: () -> Boolean): AutomaticRunMarker? {
        val saved = synchronized(lock) { store.read() }
        val leftover = saved.filterKeys { it.startsWith(RUN) }
        val crashed = leftover.values.mapNotNull(::decodeMarker).firstOrNull { it.version == version && countsAsCrash(it, previousExit(it), boot()) }
            ?.takeIf { automaticOn() }
        val changes = leftover.keys.associateWithTo(mutableMapOf<String, String?>()) { null }
        if (crashed != null) changes[PAUSE] = encodePause(AutomaticSyncPause(crashed.vault, crashed.startedAt, announce = true))
        else if (saved[PAUSE]?.let { decodePause(it)?.first != version } == true) changes[PAUSE] = null
        if (changes.isNotEmpty()) { synchronized(lock) { store.write(changes) }; changed.value += 1 }
        return crashed
    }

    /** The notice was shown; the pause stays. */
    fun noticeSeen() = synchronized(lock) {
        val pause = pause() ?: return@synchronized
        if (pause.announce) { check(store.write(mapOf(PAUSE to encodePause(pause.copy(announce = false))))); changed.value += 1 }
    }

    fun resume() = synchronized(lock) {
        if (PAUSE in store.read()) { check(store.write(mapOf(PAUSE to null))); changed.value += 1 }
    }

    private fun encodePause(pause: AutomaticSyncPause) = listOf(version, pause.at, pause.announce, pause.vault).joinToString("\n")

    companion object {
        private const val RUN = "run:"
        private const val PAUSE = "pause"
        private val lock = Any()
        private val changed = MutableStateFlow(0L)
        /** Bumps whenever automatic sync is paused or resumed. */
        val changes: StateFlow<Long> = changed.asStateFlow()

        // The vault path comes last because it is the only part that may contain a line break.
        private fun decodeMarker(raw: String): AutomaticRunMarker? = runCatching {
            val (at, pid, version, boot, vault) = raw.split("\n", limit = 5)
            AutomaticRunMarker(vault, at.toLong(), pid.toInt(), version.toInt(), boot.toInt())
        }.getOrNull()
        private fun decodePause(raw: String): Pair<Int, AutomaticSyncPause>? = runCatching {
            val (version, at, announce, vault) = raw.split("\n", limit = 4)
            version.toInt() to AutomaticSyncPause(vault, at.toLong(), announce.toBooleanStrict())
        }.getOrNull()

        /** A reboot, force stop, app update or ordinary system stop is not the vault's fault. */
        internal fun countsAsCrash(marker: AutomaticRunMarker, exit: PreviousExit, boot: Int): Boolean = when (exit) {
            is PreviousExit.Reason -> exit.reason in setOf(ApplicationExitInfo.REASON_CRASH, ApplicationExitInfo.REASON_CRASH_NATIVE,
                ApplicationExitInfo.REASON_ANR, ApplicationExitInfo.REASON_LOW_MEMORY)
            PreviousExit.Unrecorded -> false
            // Only a reboot can be told apart here (and an update, by the marker's version).
            PreviousExit.Unsupported -> marker.boot == boot
        }

        fun previousExit(context: Context, marker: AutomaticRunMarker): PreviousExit {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return PreviousExit.Unsupported
            return runCatching {
                context.getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(context.packageName, marker.pid, 0)
                    .filter { it.timestamp >= marker.startedAt }.minByOrNull { it.timestamp }?.let { PreviousExit.Reason(it.reason) }
            }.getOrNull() ?: PreviousExit.Unrecorded
        }
    }
}
