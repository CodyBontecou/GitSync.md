package com.bontecou.syncmd.sync

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.bontecou.syncmd.services.ConnectivityMonitor
import dagger.hilt.EntryPoint
import dagger.hilt.InstallIn
import dagger.hilt.android.EntryPointAccessors
import dagger.hilt.components.SingletonComponent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File
import javax.inject.Inject
import javax.inject.Singleton

/**
 * Replays the [OfflineQueue] when the connection returns: 2 s after an offline→online change it runs each
 * queued vault in order, drops vaults that are no longer cloned and stops if the device goes offline again.
 */
@Singleton
class OfflineReplay(
    private val queue: OfflineQueue,
    private val online: () -> Boolean,
    private val cloned: (String) -> Boolean,
    private val run: suspend (String, QueuedOp) -> Unit,
    private val settle: Long = 2_000,
) {
    @Inject constructor(queue: OfflineQueue, connectivity: ConnectivityMonitor, runner: VaultSyncRunner) :
        this(queue, { connectivity.online.value }, { File(it, ".git").exists() }, runner::replay)

    private val mutex = Mutex()

    /** Runs the queue once; returns how many vaults ran. */
    suspend fun replayAll(): Int = mutex.withLock {
        var ran = 0
        for ((path, _) in queue.snapshot()) {
            if (!online()) break
            val op = queue.get(path) ?: continue
            if (!cloned(path)) { queue.clear(path); continue }
            run(path, op)
            ran++
        }
        ran
    }

    /** Watches [monitor]; call once from the application. */
    fun start(scope: CoroutineScope, monitor: ConnectivityMonitor) { watch(scope, monitor.online) }

    internal fun watch(scope: CoroutineScope, onlineFlow: kotlinx.coroutines.flow.Flow<Boolean>) {
        scope.launch {
            var wasOnline = false // starting online with a saved queue replays too (the process may have been killed offline)
            onlineFlow.collectLatest { now ->
                val back = !wasOnline && now
                wasOnline = now
                if (back && queue.snapshot().isNotEmpty()) {
                    delay(settle)
                    if (online()) replayAll()
                }
            }
        }
    }
}

@EntryPoint @InstallIn(SingletonComponent::class)
interface OfflineReplayEntryPoint { fun replay(): OfflineReplay }

/** A one-time WorkManager job with a CONNECTED constraint, so the replay also happens with the app closed. */
object OfflineQueueJobs {
    const val NAME = "offline-queue-replay"
    fun schedule(context: Context) {
        WorkManager.getInstance(context).enqueueUniqueWork(NAME, ExistingWorkPolicy.KEEP,
            OneTimeWorkRequestBuilder<OfflineQueueWorker>()
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build())
    }
}

class OfflineQueueWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = try {
        com.bontecou.syncmd.push.PushRuntime.ready.await()
        EntryPointAccessors.fromApplication(applicationContext, OfflineReplayEntryPoint::class.java).replay().replayAll()
        Result.success()
    } catch (cancelled: CancellationException) { throw cancelled }
    catch (_: Exception) { Result.failure() }
}
