package com.bontecou.syncmd.milestones

import com.google.gson.JsonArray
import com.google.gson.JsonObject

/** The `POST /_i/v1/app-events` body. Exactly these keys; nothing else is ever sent. */
object MilestonePayload {
    private val versionPattern = Regex("""^\d{1,3}\.\d{1,3}(\.\d{1,3})?$""")

    const val PLATFORM = "android"
    const val MAX_BYTES = 4000

    /** `MAJOR.MINOR[.PATCH]` only; a suffixed version (`-debug`, `-e2e`) is never sent. */
    fun sanitizedVersion(versionName: String?): String? = versionName?.takeIf { versionPattern.matches(it) }

    fun json(basis: ConsentBasis, version: String, events: List<Milestone>): String {
        require(events.size in 1..MilestoneLedger.MAX_BATCH) // A batch has 1-20 events.
        val body = JsonObject().apply {
            addProperty("consent", basis.wire)
            addProperty("platform", PLATFORM)
            addProperty("version", version)
            add("events", JsonArray().apply {
                events.forEach { event ->
                    add(JsonObject().apply {
                        addProperty("name", event.name.wire)
                        addProperty("label", event.label)
                    })
                }
            })
        }.toString()
        check(body.toByteArray(Charsets.UTF_8).size <= MAX_BYTES) // The server rejects larger bodies.
        return body
    }
}
