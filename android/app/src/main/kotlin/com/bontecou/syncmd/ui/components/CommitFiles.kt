package com.bontecou.syncmd.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.bontecou.syncmd.R
import com.bontecou.syncmd.data.models.CommitFileChange
import com.bontecou.syncmd.data.models.DiffStatus
import com.bontecou.syncmd.ui.theme.M3
import com.bontecou.syncmd.ui.theme.M3Button
import com.bontecou.syncmd.ui.theme.M3ButtonSize
import com.bontecou.syncmd.ui.theme.M3ButtonStyle
import com.bontecou.syncmd.ui.theme.M3Note
import com.bontecou.syncmd.ui.theme.M3NoteTone
import com.bontecou.syncmd.ui.theme.M3Spinner
import com.bontecou.syncmd.ui.theme.M3Type
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.theme.m3GroupedItem
import com.bontecou.syncmd.ui.theme.m3TopDivider
import com.bontecou.syncmd.ui.viewmodels.CommitFilesState

/** Lines a row up with [CommitItem]'s text and, unless it is the last commit, continues its timeline spine. */
@Composable
private fun Modifier.underCommit(lastInList: Boolean): Modifier {
    val line = M3.colors.outlineVar
    return fillMaxWidth().drawBehind {
        if (!lastInList) {
            val center = 32.dp.toPx()
            val x = if (layoutDirection == LayoutDirection.Rtl) size.width - center else center
            drawLine(line, Offset(x, 0f), Offset(x, size.height), 2.dp.toPx())
        }
    }.padding(start = 54.dp, end = 16.dp)
}

/** "3 files changed" above the rows of an expanded commit; a spinner while they load, Retry when that failed. */
@Composable
fun CommitFilesHeader(files: CommitFilesState?, onRetry: () -> Unit, lastInList: Boolean) {
    val c = M3.colors
    Box(Modifier.underCommit(lastInList).padding(bottom = if ((files as? CommitFilesState.Loaded)?.files?.isNotEmpty() == true) 8.dp else 14.dp)) {
        when (files) {
            null, CommitFilesState.Loading -> Row(Modifier.testTag("commit-files-loading").semantics(mergeDescendants = true) {},
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                M3Spinner(color = c.onVar)
                Text(stringResource(R.string.commit_files_loading), style = M3Type.badge, color = c.onVar)
            }
            CommitFilesState.Failed -> M3Note(stringResource(R.string.commit_files_failed),
                Modifier.testTag("commit-files-failed").semantics { liveRegion = LiveRegionMode.Polite }, tone = M3NoteTone.Warn) {
                M3Button(stringResource(R.string.add_clone_retry), onRetry, Modifier.testTag("commit-files-retry"),
                    style = M3ButtonStyle.OutlinedContent, size = M3ButtonSize.Small)
            }
            is CommitFilesState.Loaded -> Text(pluralStringResource(R.plurals.commit_files_changed, files.files.size, files.files.size),
                Modifier.testTag("commit-files-count").semantics { heading() }, style = M3Type.badge, color = c.onVar)
        }
    }
}

/** One changed file: an A/M/D/R badge, the name, its folder and, for a rename, "from <old path>". */
@Composable
fun CommitFileRow(file: CommitFileChange, index: Int, count: Int, lastInList: Boolean) {
    val c = M3.colors
    val (letter, ink, label) = when (file.status) {
        DiffStatus.ADDED, DiffStatus.COPIED -> Triple("A", c.addInk, R.string.tide_merge_diff_added)
        DiffStatus.DELETED -> Triple("D", c.delInk, R.string.tide_merge_diff_deleted)
        DiffStatus.RENAMED -> Triple("R", c.behind, R.string.tide_merge_diff_renamed)
        DiffStatus.TYPE_CHANGE -> Triple("T", c.behind, R.string.tide_merge_diff_type_changed)
        DiffStatus.MODIFIED, DiffStatus.UNKNOWN -> Triple("M", c.behind, R.string.tide_merge_diff_modified)
    }
    val spoken = stringResource(label)
    val deleted = file.status == DiffStatus.DELETED
    Box(Modifier.underCommit(lastInList).padding(bottom = if (index == count - 1) 14.dp else 0.dp)) {
        Row(
            Modifier.fillMaxWidth().m3GroupedItem(index, count, c.cLow, radius = 16.dp).m3TopDivider(index > 0, c.outlineVar)
                .heightIn(min = 52.dp).padding(horizontal = 14.dp, vertical = 8.dp)
                .testTag("commit-file").semantics(mergeDescendants = true) {},
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(Modifier.size(26.dp).background(ink.copy(alpha = 0.12f), RoundedCornerShape(8.dp))
                .clearAndSetSemantics { contentDescription = spoken }, contentAlignment = Alignment.Center) {
                Text(letter, style = M3Type.metaStrong, color = ink)
            }
            Column(Modifier.weight(1f)) {
                Text(file.path.substringAfterLast('/'), style = M3Type.bodyMedium, color = if (deleted) c.onVar else c.on,
                    textDecoration = if (deleted) TextDecoration.LineThrough else null, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                val oldPath = file.oldPath?.takeIf { file.status == DiffStatus.RENAMED }
                Text(file.path.substringBeforeLast('/', "") + "/", style = M3Type.meta, color = c.onVar,
                    maxLines = 1, overflow = TextOverflow.StartEllipsis)
                if (oldPath != null) Text(stringResource(R.string.commit_files_from, oldPath), style = M3Type.meta, color = c.onVar,
                    maxLines = 1, overflow = TextOverflow.StartEllipsis)
            }
        }
    }
}

@Composable
private fun PreviewCommitFiles(dark: Boolean) = SyncMdTheme(darkTheme = dark) {
    val files = listOf(
        CommitFileChange("README.md", DiffStatus.MODIFIED),
        CommitFileChange("ideas/café-日記.md", DiffStatus.ADDED),
        CommitFileChange("old-inbox.md", DiffStatus.DELETED),
        CommitFileChange("projects/plan.md", DiffStatus.RENAMED, "ideas/draft.md"),
    )
    Column(Modifier.background(M3.colors.surface)) {
        CommitFilesHeader(CommitFilesState.Loaded(files), {}, false)
        files.forEachIndexed { index, file -> CommitFileRow(file, index, files.size, false) }
        CommitFilesHeader(CommitFilesState.Loading, {}, false)
        CommitFilesHeader(CommitFilesState.Failed, {}, true)
    }
}

@Preview(name = "Commit files · light") @Composable private fun PreviewCommitFilesLight() = PreviewCommitFiles(false)
@Preview(name = "Commit files · dark") @Composable private fun PreviewCommitFilesDark() = PreviewCommitFiles(true)
