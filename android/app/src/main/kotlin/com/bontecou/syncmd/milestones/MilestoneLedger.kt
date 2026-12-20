package com.bontecou.syncmd.milestones

/**
 * The once-per-install set and the unsent queue. Pure; [AppMilestones] persists it.
 *
 * A pair is recorded at most once per install. A pair that arrives while the queue is full is
 * dropped without being marked recorded, so it can still count later.
 */
class MilestoneLedger(
    recorded: Set<String> = emptySet(),
    queue: List<Milestone> = emptyList(),
    /** [MAX_QUEUE]; smaller only in tests (the contract has fewer than 50 pairs). */
    private val maxQueue: Int = MAX_QUEUE,
) {
    private val recordedKeys = recorded.toMutableSet()
    private val pending = queue.distinctBy { it.key }.take(maxQueue).toMutableList()

    val recorded: Set<String> get() = recordedKeys.toSet()
    val queue: List<Milestone> get() = pending.toList()

    /** Returns true when [milestone] was queued. */
    fun record(milestone: Milestone, sharing: Boolean): Boolean {
        if (!sharing || milestone.key in recordedKeys || pending.size >= maxQueue) return false
        recordedKeys += milestone.key
        pending += milestone
        return true
    }

    /** The next batch to send: up to [MAX_BATCH] pairs, oldest first. */
    fun nextBatch(): List<Milestone> = pending.take(MAX_BATCH)

    /**
     * Applies a send result for [batch]: `204` (delivered) and `400` (can never succeed) remove it;
     * anything else, including no response, keeps it. Returns true when the queue changed.
     */
    fun applyResult(batch: List<Milestone>, status: Int): Boolean {
        if (status != 204 && status != 400) return false
        val keys = batch.mapTo(HashSet()) { it.key }
        return pending.removeAll { it.key in keys }
    }

    /** Sharing turned off: the unsent queue is deleted at once. The recorded set stays. */
    fun clearQueue() = pending.clear()

    companion object {
        const val MAX_QUEUE = 50
        const val MAX_BATCH = 20
    }
}
