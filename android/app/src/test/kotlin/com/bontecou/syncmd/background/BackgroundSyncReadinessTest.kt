package com.bontecou.syncmd.background

import android.net.ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED
import android.net.ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED
import android.net.ConnectivityManager.RESTRICT_BACKGROUND_STATUS_WHITELISTED
import com.bontecou.syncmd.R
import com.bontecou.syncmd.background.BackgroundSyncBlocker.BACKGROUND_RESTRICTED
import com.bontecou.syncmd.background.BackgroundSyncBlocker.BATTERY_SAVER
import com.bontecou.syncmd.background.BackgroundSyncBlocker.DATA_SAVER
import com.google.common.truth.Truth.assertThat
import com.google.common.truth.Truth.assertWithMessage
import org.junit.Test

class BackgroundSyncReadinessTest {
    @Test fun everyCombinationOfSystemStatesShowsTheStrongestBlocker() {
        val off = RESTRICT_BACKGROUND_STATUS_DISABLED; val exempt = RESTRICT_BACKGROUND_STATUS_WHITELISTED; val on = RESTRICT_BACKGROUND_STATUS_ENABLED
        val expected = mapOf(
            Triple(false, false, off) to null,
            Triple(false, false, exempt) to null,
            Triple(false, false, on) to DATA_SAVER,
            Triple(false, true, off) to BATTERY_SAVER,
            Triple(false, true, exempt) to BATTERY_SAVER,
            Triple(false, true, on) to BATTERY_SAVER,
            Triple(true, false, off) to BACKGROUND_RESTRICTED,
            Triple(true, false, exempt) to BACKGROUND_RESTRICTED,
            Triple(true, false, on) to BACKGROUND_RESTRICTED,
            Triple(true, true, off) to BACKGROUND_RESTRICTED,
            Triple(true, true, exempt) to BACKGROUND_RESTRICTED,
            Triple(true, true, on) to BACKGROUND_RESTRICTED,
        )
        expected.forEach { (state, blocker) ->
            val (restricted, powerSave, dataSaver) = state
            assertWithMessage("$state").that(BackgroundSyncBlocker.of(restricted, powerSave, dataSaver)).isEqualTo(blocker)
        }
    }

    @Test fun eachBlockerNamesItsOwnCauseAndEffect() {
        assertThat(BackgroundSyncBlocker.entries.associateWith { it.title to it.detail }).containsExactly(
            BACKGROUND_RESTRICTED, R.string.background_blocked_restricted to R.string.background_blocked_restricted_detail,
            BATTERY_SAVER, R.string.background_blocked_battery_saver to R.string.background_blocked_battery_saver_detail,
            DATA_SAVER, R.string.background_blocked_data_saver to R.string.background_blocked_data_saver_detail,
        )
    }
}
