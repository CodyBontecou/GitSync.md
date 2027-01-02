package com.bontecou.syncmd

import android.view.ViewGroup
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.bontecou.syncmd.ui.adaptive.InlineCommitFormContent
import com.bontecou.syncmd.ui.adaptive.TabletopPanes
import com.bontecou.syncmd.ui.components.CommitFile
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.util.AdaptiveInfo
import com.bontecou.syncmd.ui.util.FoldInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** Issue #659: the tabletop commit form stays clear of the on-screen keyboard. Insets are dispatched by the test. */
class TabletopCommitKeyboardTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val form get() = compose.onNodeWithTag("tabletop-commit")
    private val shown = mutableStateOf(true)
    /** Shrinks the panes' space, as the keyboard does with the window before Android 15. */
    private val bottomInset = mutableStateOf(0)
    private val buttons = listOf("tabletop-discard", "tabletop-commit-only", "tabletop-commit-push")

    private fun keyboard(heightPx: Int) {
        compose.runOnUiThread {
            val view = compose.activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0)
            ViewCompat.dispatchApplyWindowInsets(view, WindowInsetsCompat.Builder()
                .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, heightPx))
                .setVisible(WindowInsetsCompat.Type.ime(), heightPx > 0).build())
        }
        compose.waitForIdle()
    }

    /** Shows the panes with a hinge across the middle of the window; returns the window height and the hinge. */
    private fun show(): Pair<Int, FoldInfo> {
        val fold = mutableStateOf<FoldInfo?>(null)
        compose.setContent {
            SyncMdTheme {
                var message by remember { mutableStateOf("") }
                if (shown.value) Box(Modifier.fillMaxSize().padding(bottom = with(LocalDensity.current) { bottomInset.value.toDp() }).testTag("window")) {
                    TabletopPanes(AdaptiveInfo(840, 700, fold = fold.value), diff = { Box(Modifier.fillMaxSize().testTag("diff")) }) {
                        InlineCommitFormContent(
                            files = listOf(CommitFile("a.md", staged = true, deleted = false, added = false)), counts = emptyMap(),
                            branch = "main", remote = "origin", message = message, onMessage = { message = it }, onToggle = { _, _ -> },
                            enabled = true, canCommit = true, canPush = true, committing = false, pushing = false,
                            onDiscard = {}, onCommitOnly = {}, onCommitAndPush = {},
                        )
                    }
                }
            }
        }
        val bounds = compose.onNodeWithTag("window").fetchSemanticsNode().boundsInWindow
        val middle = bounds.center.y.toInt()
        val hinge = FoldInfo(0, middle - 20, bounds.right.toInt(), middle + 20, vertical = false, halfOpened = true, separating = true)
        compose.runOnIdle { fold.value = hinge }
        return bounds.bottom.toInt() to hinge
    }

    @Test fun keyboardMovesTheFormAboveTheFoldAndBackWithoutLosingFocusOrText() {
        val (bottom, hinge) = show()
        keyboard(0)
        assertTrue(form.fetchSemanticsNode().boundsInWindow.top >= hinge.bottom)
        compose.onNodeWithTag("diff").assertIsDisplayed()
        compose.onNodeWithTag("tabletop-message").performClick().performTextInput("Draft")

        // Nearly as tall as the lower half, as on a half-open foldable.
        keyboard((bottom - hinge.bottom) * 9 / 10)
        val lifted = form.fetchSemanticsNode().boundsInWindow
        assertTrue("$lifted crosses $hinge", lifted.bottom <= hinge.top)
        compose.onNodeWithTag("diff").assertIsNotDisplayed()
        buttons.forEach { compose.onNodeWithTag(it).assertIsDisplayed() }
        compose.onNodeWithTag("tabletop-message").assertIsDisplayed().assertIsFocused().performTextInput(" two")
        compose.onNodeWithTag("tabletop-message").assertTextContains("Draft two")

        keyboard(0)
        assertTrue(form.fetchSemanticsNode().boundsInWindow.top >= hinge.bottom)
        compose.onNodeWithTag("diff").assertIsDisplayed()
        compose.onNodeWithTag("tabletop-message").assertTextContains("Draft two")
    }

    @Test fun keyboardTallerThanTheLowerHalfStillLeavesTheButtonsVisible() {
        val (bottom, hinge) = show()
        val height = bottom - hinge.top + 60
        keyboard(height)
        buttons.forEach {
            assertTrue(it, compose.onNodeWithTag(it).fetchSemanticsNode().boundsInWindow.bottom <= bottom - height)
            compose.onNodeWithTag(it).assertIsDisplayed()
        }
    }

    @Test fun aShortKeyboardKeepsTheFormBelowTheFold() {
        val (bottom, hinge) = show()
        keyboard(0)
        val before = form.fetchSemanticsNode().boundsInWindow
        keyboard(60)
        val after = form.fetchSemanticsNode().boundsInWindow
        assertTrue(after.top >= hinge.bottom)
        assertEquals(before.bottom - 60f, after.bottom, 1f)
        assertTrue(after.bottom <= bottom - 60)
    }

    @Test fun aWindowShrunkByTheKeyboardAlsoMovesTheFormAboveTheFold() {
        val (bottom, hinge) = show()
        keyboard(0)
        compose.runOnIdle { bottomInset.value = (bottom - hinge.bottom) * 9 / 10 }
        assertTrue(form.fetchSemanticsNode().boundsInWindow.bottom <= hinge.top)
        buttons.forEach { compose.onNodeWithTag(it).assertIsDisplayed() }
        compose.runOnIdle { bottomInset.value = 0 }
        assertTrue(form.fetchSemanticsNode().boundsInWindow.top >= hinge.bottom)
    }

    @Test fun theWindowIsNotPannedByTheKeyboardWhileThePanesAreShown() {
        fun mode() = compose.activity.window.attributes.softInputMode and WindowManager.LayoutParams.SOFT_INPUT_MASK_ADJUST
        val before = mode()
        show()
        @Suppress("DEPRECATION")
        assertEquals(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE, mode())
        compose.runOnIdle { shown.value = false }
        compose.waitForIdle()
        assertEquals(before, mode())
    }
}
