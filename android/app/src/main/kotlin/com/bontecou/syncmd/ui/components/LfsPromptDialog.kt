package com.bontecou.syncmd.ui.components

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import com.bontecou.syncmd.R
import com.bontecou.syncmd.ui.theme.M3
import com.bontecou.syncmd.ui.theme.M3Dialog
import com.bontecou.syncmd.ui.theme.M3DialogAction
import com.bontecou.syncmd.ui.theme.M3Type
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.viewmodels.DiffViewModel

/** Opens Git › Large files for a repository path; null (previews, hosts without navigation) hides "Choose files". */
val LocalOpenLargeFiles = staticCompositionLocalOf<((String) -> Unit)?> { null }

private const val MAX_NAMES = 5

/** Asks about the files that stopped a stage or commit, when [diffVM] has any. [onLeave] runs before Large files opens. */
@Composable
internal fun LfsPromptHost(diffVM: DiffViewModel, singleFile: Boolean = false, onLeave: () -> Unit = {}) {
    val prompt = diffVM.lfsPrompt.collectAsState().value?.takeIf { it.singleFile == singleFile } ?: return
    val open = LocalOpenLargeFiles.current
    LfsPromptDialog(prompt.plan.candidates.map { it.path }, prompt.reviewChanged,
        onUseLfs = { diffVM.useLfs(prompt) },
        onChooseFiles = open?.let { { diffVM.chooseLfsFiles(prompt); onLeave(); it(prompt.plan.path) } },
        onNotNow = diffVM::dismissLfsPrompt)
}

/**
 * Back from Large files: stages what was decided there, with its rules. Waits until the screen is in
 * front again, so nothing is staged while it is still leaving. Not tied to saved state, which
 * navigation restores. Call it before a form's own "include everything" step.
 */
@Composable
internal fun LfsChoiceResume(diffVM: DiffViewModel) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val state by lifecycle.currentStateFlow.collectAsState()
    val diff by diffVM.diff.collectAsState()
    val isLoading by diffVM.isLoading.collectAsState()
    LaunchedEffect(state, diff, isLoading) {
        if (diff != null && !isLoading && lifecycle.currentState == Lifecycle.State.RESUMED) diffVM.stageLfsChoice()
    }
}

/** "Use Git LFS?" with the file count and names. */
@Composable
internal fun LfsPromptDialog(paths: List<String>, reviewChanged: Boolean, onUseLfs: () -> Unit, onChooseFiles: (() -> Unit)?, onNotNow: () -> Unit) {
    val c = M3.colors
    M3Dialog(
        onDismissRequest = onNotNow,
        title = stringResource(R.string.lfs_prompt_title),
        modifier = Modifier.testTag("lfs-prompt"),
        text = pluralStringResource(R.plurals.lfs_prompt_body, paths.size, paths.size),
        stackedActions = true,
        content = {
            paths.take(MAX_NAMES).forEach { path ->
                Text(path, style = M3Type.meta.copy(textDirection = TextDirection.Ltr), color = c.on,
                    modifier = Modifier.padding(top = 4.dp).testTag("lfs-prompt-file:$path"))
            }
            val more = paths.size - MAX_NAMES
            if (more > 0) Text(pluralStringResource(R.plurals.lfs_prompt_more, more, more), style = M3Type.bodySmall, color = c.onVar,
                modifier = Modifier.padding(top = 4.dp))
            if (reviewChanged) Text(stringResource(R.string.lfs_prompt_changed), style = M3Type.bodySmall, color = c.error,
                modifier = Modifier.padding(top = 12.dp).testTag("lfs-prompt-changed"))
        },
    ) {
        M3DialogAction(stringResource(R.string.lfs_prompt_use), onUseLfs, Modifier.fillMaxWidth().testTag("lfs-prompt-use"), filled = true)
        if (onChooseFiles != null) M3DialogAction(stringResource(R.string.lfs_prompt_choose), onChooseFiles,
            Modifier.fillMaxWidth().testTag("lfs-prompt-choose"))
        M3DialogAction(stringResource(R.string.settings_m3_not_now), onNotNow, Modifier.fillMaxWidth().testTag("lfs-prompt-not-now"))
    }
}

@Preview(name = "Use Git LFS? · light")
@Composable
private fun LfsPromptPreview() = SyncMdTheme(darkTheme = false) {
    LfsPromptDialog(listOf("papers/field-guide.pdf", "audio/standup.m4a"), reviewChanged = false, onUseLfs = {}, onChooseFiles = {}, onNotNow = {})
}
