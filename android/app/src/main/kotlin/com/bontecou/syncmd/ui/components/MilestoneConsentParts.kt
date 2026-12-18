package com.bontecou.syncmd.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.bontecou.syncmd.R
import com.bontecou.syncmd.milestones.MilestoneConsent
import com.bontecou.syncmd.milestones.MilestoneLabels
import com.bontecou.syncmd.milestones.Milestones
import com.bontecou.syncmd.milestones.WelcomeConsent
import com.bontecou.syncmd.ui.theme.M3
import com.bontecou.syncmd.ui.theme.M3Button
import com.bontecou.syncmd.ui.theme.M3ButtonSize
import com.bontecou.syncmd.ui.theme.M3ButtonStyle
import com.bontecou.syncmd.ui.theme.M3Type

/** Test tags (resource-ids in debug builds) for Argent QA. */
object MilestoneConsentTags {
    const val NOTICE = "onboarding-analytics-notice"
    const val PROMPT = "onboarding-analytics-prompt"
    const val ALLOW = "onboarding-analytics-allow"
    const val DECLINE = "onboarding-analytics-decline"
    const val SETTINGS_TOGGLE = "settings-analytics-toggle"
}

/** Anonymous setup counts consent; null until the region rule is known (or the lookup failed), and in previews. */
@Composable
fun rememberMilestoneConsent(): MilestoneConsent? {
    val recorder = Milestones.recorder ?: return null
    val consent by recorder.consent.collectAsState()
    return consent
}

/**
 * Onboarding welcome (docs/analytics/app-milestones.md, "Consent"): one line where counts are on,
 * or one compact No thanks / Allow row in opt-in regions before a decision. Nothing while the
 * region is unknown or after No thanks.
 */
@Composable
fun WelcomeMilestoneConsent(modifier: Modifier = Modifier) {
    val consent = rememberMilestoneConsent()
    val recorder = Milestones.recorder
    val c = M3.colors
    when (consent?.welcome) {
        WelcomeConsent.NOTICE -> Text(stringResource(R.string.milestones_welcome_notice), style = M3Type.caption, color = c.onVar,
            modifier = modifier.fillMaxWidth().testTag(MilestoneConsentTags.NOTICE))
        WelcomeConsent.PROMPT -> Row(modifier.fillMaxWidth().testTag(MilestoneConsentTags.PROMPT),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.milestones_welcome_prompt), style = M3Type.caption, color = c.onVar, modifier = Modifier.weight(1f))
            M3Button(stringResource(R.string.milestones_decline), { recorder?.decline() }, Modifier.testTag(MilestoneConsentTags.DECLINE),
                style = M3ButtonStyle.Text, size = M3ButtonSize.Small)
            M3Button(stringResource(R.string.milestones_allow), {
                recorder?.allow()
                // The welcome screen is still showing: it counts now that sharing is on.
                Milestones.step(listOf(MilestoneLabels.WELCOME))
            }, Modifier.testTag(MilestoneConsentTags.ALLOW), style = M3ButtonStyle.Tonal, size = M3ButtonSize.Small)
        }
        WelcomeConsent.NONE, null -> Unit
    }
}
