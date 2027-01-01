package com.bontecou.syncmd.background

import com.bontecou.syncmd.R
import android.content.Context
import com.bontecou.syncmd.services.automation.RepositoryActionOutcome
import com.bontecou.syncmd.services.automation.RepositoryActionProblem
import com.bontecou.syncmd.services.background.BackgroundHealthKind
import com.bontecou.syncmd.services.background.BackgroundRunResult
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** One vault in one Background Sync pass ("notes ↓2", "VoxVault skipped: local edits"). */
data class BackgroundRunVault(val path: String, val name: String, val kind: BackgroundHealthKind,
    val outcome: RepositoryActionOutcome?, val problem: RepositoryActionProblem?, val pulled: Int = 0, val pushed: Boolean = false)

/** One Background Sync pass: when it ran and what each included vault did. */
data class BackgroundRun(val time: Long, val vaults: List<BackgroundRunVault>)

/**
 * Background Sync › Recent runs. Private app preferences, newest first, at most [LIMIT] passes.
 * Names and paths stay on this phone; nothing here is exported with diagnostics.
 */
class BackgroundRunHistory(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("background_runs", Context.MODE_PRIVATE)

    fun runs(): List<BackgroundRun> = synchronized(lock) {
        val raw = prefs.getString("runs", null) ?: return@synchronized emptyList()
        runCatching {
            val array = JSONArray(raw)
            (0 until array.length()).map { index ->
                val run = array.getJSONObject(index)
                val vaults = run.getJSONArray("vaults")
                BackgroundRun(run.getLong("time"), (0 until vaults.length()).map { v ->
                    val o = vaults.getJSONObject(v)
                    BackgroundRunVault(o.getString("path"), o.getString("name"), BackgroundHealthKind.valueOf(o.getString("kind")),
                        o.optString("outcome").takeIf { it.isNotEmpty() }?.let(RepositoryActionOutcome::valueOf),
                        o.optString("problem").takeIf { it.isNotEmpty() }?.let(RepositoryActionProblem::valueOf),
                        o.optInt("pulled", 0), o.optBoolean("pushed", false))
                })
            }
        }.getOrDefault(emptyList())
    }

    fun record(run: BackgroundRun) = synchronized(lock) {
        if (run.vaults.isEmpty()) return@synchronized
        val next = (listOf(run) + runs()).take(LIMIT)
        val array = JSONArray()
        next.forEach { r ->
            array.put(JSONObject().put("time", r.time).put("vaults", JSONArray().apply {
                r.vaults.forEach { v ->
                    put(JSONObject().put("path", v.path).put("name", v.name).put("kind", v.kind.name)
                        .put("outcome", v.outcome?.name ?: "").put("problem", v.problem?.name ?: "")
                        .put("pulled", v.pulled).put("pushed", v.pushed))
                }
            }))
        }
        prefs.edit().putString("runs", array.toString()).apply()
        changed.value = changed.value + 1
    }

    fun clear() = synchronized(lock) { prefs.edit().remove("runs").apply(); changed.value = changed.value + 1 }

    companion object {
        const val LIMIT = 20
        private val lock = Any()
        private val changed = MutableStateFlow(0L)
        /** Bumps whenever a pass is recorded. */
        val changes: StateFlow<Long> = changed.asStateFlow()

        /** Builds the record for a finished pass; [previousHeads] are the HEADs the vaults had before it. */
        fun summarize(results: List<BackgroundRunResult>, previousHeads: Map<String, String?>, now: Long = System.currentTimeMillis()) =
            BackgroundRun(now, results.map { result ->
                val path = result.policy.target.path
                val outcome = result.health.outcome
                val pulledHead = outcome in setOf(RepositoryActionOutcome.PULLED, RepositoryActionOutcome.PULLED_AND_PUSHED)
                BackgroundRunVault(path, result.policy.target.name, result.health.kind, outcome, result.health.problem,
                    pulled = if (pulledHead) commitsBetween(path, previousHeads[path], result.health.head) else 0,
                    pushed = outcome in setOf(RepositoryActionOutcome.PUSHED, RepositoryActionOutcome.PULLED_AND_PUSHED))
            })

        /** Commits reachable from [to] but not from [from] (1 when the history can't be read). */
        private fun commitsBetween(path: String, from: String?, to: String?): Int {
            if (to == null || to == from) return 0
            return (com.bontecou.syncmd.services.git.CommitCount.between(path, from, to) ?: 1).coerceAtLeast(1)
        }
    }
}

/**
 * Background Sync › "Only when": the last choice made with the global switches. Each vault keeps its
 * own Wi-Fi and charging rule in its policy; this is only the starting point for a vault added while
 * the others differ (or while there are none). On first read it starts on if any included vault
 * already waits for Wi-Fi (or charging).
 */
class BackgroundConditionDefaults(context: Context) {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences("background_sync_globals", Context.MODE_PRIVATE)
    data class Values(val wifiOnly: Boolean, val chargingOnly: Boolean)

    /** Null until set or migrated. */
    fun stored(): Values? = if (prefs.contains("wifi")) Values(prefs.getBoolean("wifi", false), prefs.getBoolean("power", false)) else null

    fun save(values: Values) {
        check(prefs.edit().putBoolean("wifi", values.wifiOnly).putBoolean("power", values.chargingOnly).commit()) { app.getString(R.string.l10n_save_conditions) }
    }

    /** The last global choice; starts from [store]'s per-vault policies the first time. */
    fun read(store: BackgroundSyncStore): Values = stored() ?: run {
        val included = runCatching { store.read().policies.values.filter { it.included } }.getOrDefault(emptyList())
        Values(included.any { it.wifiOnly }, included.any { it.externalPowerOnly }).also(::save)
    }

    /** A global switch: null leaves that rule alone. It sets every vault, so it also replaces choices saved by [choose]. */
    fun setGlobal(wifiOnly: Boolean?, chargingOnly: Boolean?, store: BackgroundSyncStore) {
        val last = read(store)
        val replaced = prefs.all.keys.filter { (wifiOnly != null && it.startsWith(WIFI)) || (chargingOnly != null && it.startsWith(POWER)) }
        val edit = prefs.edit(); replaced.forEach(edit::remove)
        check(edit.commit()) { app.getString(R.string.l10n_save_conditions) }
        save(Values(wifiOnly ?: last.wifiOnly, chargingOnly ?: last.chargingOnly))
    }

    /** A rule picked in Vault settings before the vault's first inclusion, when it has no policy to keep it in yet. */
    fun choose(path: String, wifiOnly: Boolean?, chargingOnly: Boolean?) {
        val edit = prefs.edit()
        wifiOnly?.let { edit.putBoolean(WIFI + path, it) }; chargingOnly?.let { edit.putBoolean(POWER + path, it) }
        check(edit.commit()) { app.getString(R.string.l10n_save_conditions) }
    }

    /** The vault's policy holds its rules from now on. */
    fun clearChoice(path: String) { prefs.edit().remove(WIFI + path).remove(POWER + path).apply() }

    private fun chosen(key: String): Boolean? = if (prefs.contains(key)) prefs.getBoolean(key, false) else null

    /**
     * What the vault at [path] runs with: its own rules (or the ones picked before its first inclusion), else what
     * every included vault shares, else the last global choice.
     */
    fun forVault(path: String, store: BackgroundSyncStore): Values {
        val configuration = store.read(); val own = configuration.policies[path]; val last = read(store)
        return Values(own?.wifiOnly ?: chosen(WIFI + path) ?: configuration.shared { it.wifiOnly } ?: last.wifiOnly,
            own?.externalPowerOnly ?: chosen(POWER + path) ?: configuration.shared { it.externalPowerOnly } ?: last.chargingOnly)
    }

    private companion object { const val WIFI = "wifi:"; const val POWER = "power:" }
}

/** Runs [BackgroundSyncBackend.run] and records the pass in [BackgroundRunHistory]. */
internal suspend fun BackgroundSyncBackend.runAndRecord(history: BackgroundRunHistory): List<BackgroundRunResult> {
    val before = runCatching { store.read().policies.mapValues { it.value.health.head } }.getOrDefault(emptyMap())
    val results = kotlinx.coroutines.withContext(com.bontecou.syncmd.services.diagnostics.DiagnosticScope(background = true)) { run() }
    runCatching { history.record(BackgroundRunHistory.summarize(results, before)) }
    // Background passes count toward the review prompt but never show it.
    if (results.any { it.health.outcome in com.bontecou.syncmd.review.syncedOutcomes }) com.bontecou.syncmd.review.ReviewPrompts.shared?.countSuccess()
    return results
}
