package com.bontecou.syncmd.sync

import android.content.Context
import android.content.SharedPreferences
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.net.URLDecoder
import java.net.URLEncoder
import javax.inject.Inject
import javax.inject.Singleton

/** What a vault is waiting to do once the phone is back online (iOS `QueuedOperation`). */
enum class QueuedOp {
    PUSH, PULL, SYNC;

    /** The same operation stays; different operations become a [SYNC]. */
    fun merged(with: QueuedOp): QueuedOp = if (this == with) this else SYNC
}

/**
 * Vault path → the network operation waiting for a connection. Saved in SharedPreferences, in
 * insertion order (replay runs vaults in the order they were queued), and observable for Home.
 */
@Singleton
class OfflineQueue(private val prefs: SharedPreferences) {
    @Inject constructor(@ApplicationContext context: Context) :
        this(context.getSharedPreferences("sync_md_offline_queue", Context.MODE_PRIVATE))

    private val lock = Any()
    private val _entries = MutableStateFlow(read())
    val entries: StateFlow<Map<String, QueuedOp>> = _entries.asStateFlow()

    fun snapshot(): Map<String, QueuedOp> = _entries.value
    fun get(path: String): QueuedOp? = _entries.value[path]

    /** Queues [op] for [path], merging with what is already waiting. Returns the stored operation. */
    fun enqueue(path: String, op: QueuedOp): QueuedOp = synchronized(lock) {
        val current = LinkedHashMap(_entries.value)
        val stored = current[path]?.merged(op) ?: op
        current[path] = stored
        write(current)
        stored
    }

    /** Clears a vault's entry (any successful network round trip, or the vault is gone). */
    fun clear(path: String) = synchronized(lock) {
        if (path !in _entries.value) return@synchronized
        write(LinkedHashMap(_entries.value).also { it.remove(path) })
    }

    private fun write(map: Map<String, QueuedOp>) {
        prefs.edit().putString(KEY, map.entries.joinToString("\n") { (path, op) -> URLEncoder.encode(path, "UTF-8") + "=" + op.name }).apply()
        _entries.value = map
    }

    private fun read(): Map<String, QueuedOp> {
        val out = LinkedHashMap<String, QueuedOp>()
        prefs.getString(KEY, null)?.lineSequence()?.forEach { line ->
            val at = line.lastIndexOf('=')
            if (at <= 0) return@forEach
            val op = QueuedOp.entries.firstOrNull { it.name == line.substring(at + 1) } ?: return@forEach
            out[URLDecoder.decode(line.substring(0, at), "UTF-8")] = op
        }
        return out
    }

    private companion object { const val KEY = "queue" }
}
