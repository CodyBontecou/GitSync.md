package com.bontecou.syncmd.background

import android.content.Context
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import androidx.work.*
import com.bontecou.syncmd.push.BackgroundPullNotifications
import com.bontecou.syncmd.push.PushRuntime
import com.bontecou.syncmd.services.background.BackgroundConfiguration
import dagger.hilt.EntryPoint
import dagger.hilt.InstallIn
import dagger.hilt.android.EntryPointAccessors
import dagger.hilt.components.SingletonComponent
import kotlinx.coroutines.CancellationException
import java.util.concurrent.TimeUnit

@EntryPoint @InstallIn(SingletonComponent::class)
interface BackgroundSyncEntryPoint { fun background(): BackgroundSyncBackend }
object BackgroundSyncJobs {
    const val PERIODIC = "background-sync-periodic"
    const val NOW = "background-sync-now"
    private fun constraints() = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()
    /**
     * The loosest constraints any included vault needs; the runner then checks each vault's own rules.
     * Wi-Fi is the transport, as in [BackgroundSyncBackend.systemConditions], so metered Wi-Fi counts and
     * unmetered mobile data doesn't. A VPN over Wi-Fi counts too.
     */
    internal fun periodicConstraints(configuration: BackgroundConfiguration): Constraints = Constraints.Builder().apply {
        if (configuration.needsWifi) setRequiredNetworkRequest(NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET).addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), NetworkType.CONNECTED)
        else setRequiredNetworkType(NetworkType.CONNECTED)
        setRequiresCharging(configuration.needsExternalPower)
    }.build()
    fun schedule(context: Context) {
        val work = WorkManager.getInstance(context)
        val store = BackgroundSyncStore(context)
        val configuration = runCatching { store.read() }.getOrNull()
        if (configuration?.active != true || store.guard.pause() != null) { work.cancelUniqueWork(PERIODIC); work.cancelUniqueWork(NOW); return }
        work.enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP,
            PeriodicWorkRequestBuilder<BackgroundSyncWorker>(15, TimeUnit.MINUTES).setInitialDelay(15, TimeUnit.MINUTES).setConstraints(periodicConstraints(configuration)).build())
    }
    /** Needs only a connection, so a vault that has to wait says "Waiting for Wi-Fi" right away instead of staying queued. */
    fun now(context: Context) {
        val store = BackgroundSyncStore(context)
        require(store.read().active && store.guard.pause() == null)
        WorkManager.getInstance(context).enqueueUniqueWork(NOW, ExistingWorkPolicy.KEEP,
            OneTimeWorkRequestBuilder<BackgroundSyncWorker>().setConstraints(constraints()).build())
    }
    fun stop(context: Context) {
        WorkManager.getInstance(context).cancelUniqueWork(NOW)
        WorkManager.getInstance(context).cancelUniqueWork(PERIODIC)
        schedule(context)
    }
    fun preferencesChanged(context: Context) {
        val work = WorkManager.getInstance(context)
        work.cancelUniqueWork(PERIODIC); work.cancelUniqueWork(NOW)
        schedule(context)
    }
}
class BackgroundSyncWorker @JvmOverloads constructor(context: Context, parameters: WorkerParameters,
    private val overrideBackend: BackgroundSyncBackend? = null) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result = try {
        PushRuntime.ready.await()
        val backend = overrideBackend ?: EntryPointAccessors.fromApplication(applicationContext, BackgroundSyncEntryPoint::class.java).background()
        val before = BackgroundPullNotifications.heads(applicationContext)
        val results = backend.runAndRecord(BackgroundRunHistory(applicationContext))
        runCatching { BackgroundPullNotifications.afterBackgroundSync(applicationContext, results, before) }
        Result.success()
    } catch (cancelled: CancellationException) { throw cancelled }
    catch (_: Exception) { Result.failure() }
}
