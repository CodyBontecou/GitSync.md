package com.bontecou.syncmd.debug

import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTagsAsResourceId
import com.bontecou.syncmd.BuildConfig

/**
 * Exposes Compose testTags as Android resource-ids, so Argent e2e tests (.argent/e2e/<name>.yaml) and
 * UiAutomator can select stable ids. Debug builds only: in release the tags stay inside Compose
 * and no accessibility service can read them. Apply it at each composition root (the activity
 * content and every Dialog/Popup window, which don't inherit it).
 */
@OptIn(ExperimentalComposeUiApi::class)
fun Modifier.qaResourceIds(): Modifier =
    if (BuildConfig.DEBUG) semantics { testTagsAsResourceId = true } else this
