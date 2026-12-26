package com.bontecou.syncmd

import android.content.Intent
import android.net.Uri
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performClick
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Rule
import org.junit.Test

/**
 * Startup smoke for the real MainActivity: Hilt injection and the Compose welcome screen come up
 * without a crash, the sample vault opens, Back returns to the vault list and Settings opens.
 * The debug-only `syncmd://qa-fixture/analytics?reset=1&onboarding=1` link (debug/QaFixtures)
 * reopens the welcome screen, so the test does not depend on earlier app state.
 */
class StartupSmokeTest {
    private val fixture = Intent(
        Intent.ACTION_VIEW,
        Uri.parse("syncmd://qa-fixture/analytics?reset=1&onboarding=1"),
        InstrumentationRegistry.getInstrumentation().targetContext,
        MainActivity::class.java,
    )

    @get:Rule val compose = createAndroidComposeRule<MainActivity>()

    @Test fun welcomeScreenOpensSampleVaultAndSettings() {
        compose.activity.startActivity(fixture.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP))
        compose.waitUntil(15_000) { compose.onAllNodes(hasTestTag("onboarding-github")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("onboarding-demo").performClick()
        compose.waitUntil(15_000) { compose.onAllNodes(hasTestTag("vault-title")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Back").performClick()
        compose.waitUntil(10_000) { compose.onAllNodes(hasTestTag("open-settings")).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag("open-settings").performClick()
        compose.waitUntil(10_000) { compose.onAllNodes(hasTestTag("settings-title")).fetchSemanticsNodes().isNotEmpty() }
    }
}
