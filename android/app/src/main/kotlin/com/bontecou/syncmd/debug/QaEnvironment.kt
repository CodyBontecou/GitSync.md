package com.bontecou.syncmd.debug

import android.content.res.Configuration
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import com.bontecou.syncmd.BuildConfig

/**
 * DEBUG-only screen width for e2e tests, which can't resize a device from their steps; release
 * builds never set it. [QaFixtures]' `commit-message?width=<dp>` link sets it for this
 * process: the app is laid out as on a screen that many dp wide, by scaling the density, and the
 * adaptive layouts pick their board from the width as usual (600 and up is list-detail).
 * Dialogs and sheets are windows of their own and keep the device's density.
 */
object QaEnvironment {
    val widthDp = mutableStateOf<Int?>(null)

    @Composable
    fun Provide(content: @Composable () -> Unit) {
        val width = widthDp.value.takeIf { BuildConfig.DEBUG }
        val configuration = LocalConfiguration.current
        val density = LocalDensity.current
        val scale = if (width == null) 1f else configuration.screenWidthDp.toFloat() / width
        val scaled = if (scale == 1f) configuration else Configuration(configuration).apply {
            screenWidthDp = (configuration.screenWidthDp / scale).toInt()
            screenHeightDp = (configuration.screenHeightDp / scale).toInt()
        }
        CompositionLocalProvider(LocalConfiguration provides scaled, LocalDensity provides Density(density.density * scale, density.fontScale), content = content)
    }
}
