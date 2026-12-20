package com.bontecou.syncmd.milestones

import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.io.File

/** Everything the recorder keeps between launches. No identifiers, times or user data. */
data class MilestoneState(
    val rule: RegionRule? = null,
    val choice: SharingChoice = SharingChoice.UNSET,
    val recorded: Set<String> = emptySet(),
    val queue: List<Milestone> = emptyList(),
)

/** Persisted milestone state. [FileMilestoneStore] in the app, a fake in tests. */
interface MilestoneStore {
    fun load(): MilestoneState
    fun save(state: MilestoneState)
}

/**
 * `noBackupFilesDir/app_milestones.json`. Android never backs up or transfers `no_backup`, so a
 * reinstall or a new phone starts a new once-per-install set. Writes go through a temporary file
 * and a rename, so a crash leaves the old or the new state, never half of one.
 */
class FileMilestoneStore(private val file: File) : MilestoneStore {
    override fun load(): MilestoneState = runCatching {
        if (!file.isFile) return MilestoneState()
        val json = JsonParser.parseString(file.readText()).asJsonObject
        fun strings(key: String) = json.getAsJsonArray(key)?.mapNotNull { runCatching { it.asString }.getOrNull() }.orEmpty()
        MilestoneState(
            rule = RegionRule.fromWire(json.get("rule")?.takeUnless { it.isJsonNull }?.asString),
            choice = SharingChoice.entries.firstOrNull { it.name == json.get("choice")?.asString } ?: SharingChoice.UNSET,
            recorded = strings("recorded").toSet(),
            queue = strings("queue").mapNotNull(Milestone::fromKey),
        )
    }.getOrDefault(MilestoneState())

    override fun save(state: MilestoneState) {
        val json = JsonObject().apply {
            state.rule?.let { addProperty("rule", it.wire) }
            addProperty("choice", state.choice.name)
            add("recorded", JsonArray().apply { state.recorded.sorted().forEach(::add) })
            add("queue", JsonArray().apply { state.queue.forEach { add(it.key) } })
        }
        runCatching {
            file.parentFile?.mkdirs()
            val temporary = File(file.parentFile, file.name + ".tmp")
            temporary.writeText(json.toString())
            if (!temporary.renameTo(file)) { file.delete(); temporary.renameTo(file) }
        }
    }

    companion object {
        const val FILE_NAME = "app_milestones.json"
    }
}
