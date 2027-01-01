package com.bontecou.syncmd.background

import android.app.ActivityManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Uri
import android.os.PowerManager
import android.provider.Settings
import androidx.annotation.StringRes
import com.bontecou.syncmd.R

/**
 * Why Android delays or stops scheduled Background Sync: system settings the app can't change itself.
 * Ordered by how much they stop; only the first that applies is shown, as on iOS.
 */
enum class BackgroundSyncBlocker(@StringRes val title: Int, @StringRes val detail: Int) {
    /** The person (or the system, with their consent) restricted the app's battery use: no background jobs at all. */
    BACKGROUND_RESTRICTED(R.string.background_blocked_restricted, R.string.background_blocked_restricted_detail),
    /** Battery Saver postpones background jobs and their network access. */
    BATTERY_SAVER(R.string.background_blocked_battery_saver, R.string.background_blocked_battery_saver_detail),
    /** Data Saver is on and the app isn't exempt: no background network on metered connections. */
    DATA_SAVER(R.string.background_blocked_data_saver, R.string.background_blocked_data_saver_detail);

    /** The system screen where this can be changed. */
    fun settingsIntent(context: Context): Intent = when (this) {
        BACKGROUND_RESTRICTED -> appDetails(context)
        BATTERY_SAVER -> Intent(Settings.ACTION_BATTERY_SAVER_SETTINGS)
        DATA_SAVER -> Intent(Settings.ACTION_IGNORE_BACKGROUND_DATA_RESTRICTIONS_SETTINGS, packageUri(context))
    }

    /** Opens [settingsIntent], or the app's details when this device has no such screen. */
    fun openSettings(context: Context) {
        if (!start(context, settingsIntent(context))) start(context, appDetails(context))
    }

    companion object {
        /** [restrictBackgroundStatus] is [ConnectivityManager.getRestrictBackgroundStatus]; an app allowed unrestricted data isn't blocked. */
        fun of(backgroundRestricted: Boolean, powerSaveMode: Boolean, restrictBackgroundStatus: Int): BackgroundSyncBlocker? = when {
            backgroundRestricted -> BACKGROUND_RESTRICTED
            powerSaveMode -> BATTERY_SAVER
            restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED -> DATA_SAVER
            else -> null
        }

        fun current(context: Context): BackgroundSyncBlocker? = of(
            context.getSystemService(ActivityManager::class.java).isBackgroundRestricted,
            context.getSystemService(PowerManager::class.java).isPowerSaveMode,
            context.getSystemService(ConnectivityManager::class.java).restrictBackgroundStatus,
        )

        private fun packageUri(context: Context) = Uri.fromParts("package", context.packageName, null)
        private fun appDetails(context: Context) = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri(context))
        private fun start(context: Context, intent: Intent): Boolean =
            try { context.startActivity(intent); true }
            catch (_: ActivityNotFoundException) { false }
            catch (_: SecurityException) { false }
    }
}
