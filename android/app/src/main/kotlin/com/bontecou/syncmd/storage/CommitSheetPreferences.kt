package com.bontecou.syncmd.storage

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * App-wide "Push right after" choice of the commit sheet (issue #581), on by default and shared by
 * every vault, like the iPhone app's `commitSheet.pushRightAfter`. The first read is synchronous so
 * the sheet never shows the default before the saved choice.
 */
object CommitSheetPreferences {
    internal const val PREFS = "commit_sheet"
    internal const val KEY_PUSH_RIGHT_AFTER = "push_right_after"
    private val pushRightAfter = MutableStateFlow<Boolean?>(null)

    fun pushRightAfter(context: Context): StateFlow<Boolean?> {
        if (pushRightAfter.value == null) {
            pushRightAfter.value = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(KEY_PUSH_RIGHT_AFTER, true)
        }
        return pushRightAfter.asStateFlow()
    }

    fun setPushRightAfter(context: Context, value: Boolean) {
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean(KEY_PUSH_RIGHT_AFTER, value).apply()
        pushRightAfter.value = value
    }

    /** Debug fixtures: clears the saved choice, as on a fresh install. */
    internal fun reset(context: Context) {
        check(context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().clear().commit())
        pushRightAfter.value = null
    }

    /** Drops the in-memory value so the next read comes from storage, as after an app restart. */
    @androidx.annotation.VisibleForTesting
    internal fun forgetLoaded() { pushRightAfter.value = null }
}
