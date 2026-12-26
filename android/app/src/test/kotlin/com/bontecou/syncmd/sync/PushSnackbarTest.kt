package com.bontecou.syncmd.sync

import com.bontecou.syncmd.ui.util.UiText
import com.google.common.truth.Truth.assertThat
import org.junit.Test

class PushSnackbarTest {
    private val one = VaultSyncResult.Done(UiText.Raw("Pushed 1 commit · v · abc1234"),
        undo = UndoCommit("c1", "p1", clearsQueue = false, pushed = true), pushed = PushedCommits(1))

    @Test fun oneCommitOffersUndo() = assertThat(one.pushSnackbarAction()).isEqualTo(PushSnackbarAction.UNDO)

    @Test fun severalCommitsOfferViewAndNoUndo() {
        val many = VaultSyncResult.Done(UiText.Raw("Pushed 3 commits"), pushed = PushedCommits(3))
        assertThat(many.pushSnackbarAction()).isEqualTo(PushSnackbarAction.VIEW)
    }

    @Test fun otherResultsHaveNoSnackbarAction() {
        assertThat(VaultSyncResult.Done(UiText.Raw("Pushed to origin/main")).pushSnackbarAction()).isNull()
    }

    @Test fun snackbarStaysFiveSeconds() = assertThat(PUSH_SNACKBAR_MILLIS).isEqualTo(5_000L)
}
