package com.bontecou.syncmd.ui.screens

import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import android.graphics.BitmapFactory
import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.provider.Settings
import android.view.Surface
import android.view.TextureView
import android.widget.ImageView
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.bontecou.syncmd.R
import com.bontecou.syncmd.changelog.AppChangelog
import com.bontecou.syncmd.changelog.ChangelogEntry
import com.bontecou.syncmd.changelog.ChangelogMedia
import com.bontecou.syncmd.changelog.ChangelogParser
import com.bontecou.syncmd.changelog.ChangelogSection
import com.bontecou.syncmd.changelog.ChangelogVersion
import com.bontecou.syncmd.changelog.WhatsNewMediaPreference
import com.bontecou.syncmd.changelog.WhatsNewPreferences
import com.bontecou.syncmd.debug.qaResourceIds
import com.bontecou.syncmd.ui.theme.LocalTideColors
import com.bontecou.syncmd.ui.theme.M3
import com.bontecou.syncmd.ui.theme.M3ModalHost
import com.bontecou.syncmd.ui.theme.M3Switch
import com.bontecou.syncmd.ui.theme.SyncMdTheme
import com.bontecou.syncmd.ui.theme.TideFonts
import java.io.File

// ─── What's new: plain-text changelog (android/CHANGELOG.android.md) ─────────
//
// Same sheet as iOS (Sync.md/Views/WhatsNewSheet.swift): "GitSync.md updated" over "What's new",
// a Media switch, versions with collapsible headers, Added/Changed/Fixed labels, "-" entries,
// optional media with per-item toggles, then Continue and Full changelog.

/** Shown once after an update (AppShell). Continue, back or a tap outside records the version as seen. */
@Composable
fun WhatsNewSheet(versions: List<ChangelogVersion>, onContinue: () -> Unit) {
    M3ModalHost(onContinue, dismissOnClickOutside = true, dismissOnBackPress = true, alignment = Alignment.BottomCenter) { bars ->
        val direction = LocalLayoutDirection.current
        val shape = RoundedCornerShape(topStart = 28.dp, topEnd = 28.dp)
        Box(
            Modifier
                .statusBarsPadding()
                .padding(start = bars.calculateLeftPadding(direction), end = bars.calculateRightPadding(direction),
                    top = bars.calculateTopPadding() + 12.dp)
                .widthIn(max = 640.dp)
                .fillMaxSize()
                .clip(shape)
                .background(WhatsNewPalette.background(), shape)
                // Swallow taps so only the scrim outside the sheet dismisses it (no click semantics).
                .pointerInput(Unit) { detectTapGestures { } },
        ) {
            WhatsNewContent(versions, isFullHistory = false, onContinue = onContinue, showHandle = true,
                bottomInset = bars.calculateBottomPadding())
        }
    }
}

/** Settings › Help › What's new: every version, full screen. */
@Composable
fun WhatsNewHistoryScreen(onBack: () -> Unit) {
    val context = LocalContext.current
    val versions = remember { AppChangelog.allVersions(context) }
    BackHandler(onBack = onBack)
    Box(Modifier.fillMaxSize().background(WhatsNewPalette.background()).statusBarsPadding()) {
        WhatsNewContent(versions, isFullHistory = true, onContinue = onBack, showHandle = false, bottomInset = 0.dp)
    }
}

@Composable
private fun WhatsNewContent(
    versions: List<ChangelogVersion>,
    isFullHistory: Boolean,
    onContinue: () -> Unit,
    showHandle: Boolean,
    bottomInset: androidx.compose.ui.unit.Dp,
) {
    val context = LocalContext.current
    val c = M3.colors
    val allVersions = remember { AppChangelog.allVersions(context) }
    var showingFullHistory by rememberSaveable { mutableStateOf(false) }
    val collapsed = remember { mutableStateMapOf<String, Boolean>() }
    // Per-item overrides from the "Show video" toggles, cleared when the Media switch flips.
    val mediaOverrides = remember { mutableStateMapOf<String, Boolean>() }
    val preference by WhatsNewPreferences.media(context).collectAsState()
    val mediaPreference = preference ?: WhatsNewMediaPreference.AUTHOR_DEFAULT
    val shown = if (showingFullHistory) allVersions else versions
    val hasMedia = shown.any { it.hasMedia }
    // Full history (from Settings, or after "Full changelog"): "GitSync.md" over "Changelog" and a
    // Done button, like the other apps' changelog sheets. After an update: "GitSync.md updated" over
    // "What's new" and Continue.
    val fullMode = isFullHistory || showingFullHistory
    val appName = stringResource(R.string.app_name)
    val caption = if (fullMode) appName else stringResource(R.string.whats_new_app_updated, appName)
    val title = stringResource(if (fullMode) R.string.whats_new_changelog else R.string.settings_m3_whats_new)

    Column(
        Modifier.fillMaxSize()
            .qaResourceIds()
            .semantics { paneTitle = title }
            .testTag("whatsNew.sheet"),
    ) {
        if (showHandle) {
            Box(Modifier.fillMaxWidth().padding(top = 12.dp), contentAlignment = Alignment.Center) {
                Box(Modifier.size(width = 32.dp, height = 4.dp).background(c.outline, RoundedCornerShape(2.dp)))
            }
        }
        // Header
        Row(
            Modifier.fillMaxWidth().padding(start = 24.dp, end = 24.dp, top = if (showHandle) 20.dp else 28.dp, bottom = 16.dp),
            verticalAlignment = Alignment.Bottom,
        ) {
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(caption, Modifier.testTag("whatsNew.subtitle"), style = mono(13, 18), color = WhatsNewPalette.secondary())
                Text(title, Modifier.semantics { heading() }.testTag("whatsNew.title"),
                    style = mono(28, 34, FontWeight.SemiBold), color = WhatsNewPalette.text())
            }
            if (hasMedia) {
                val on = when (mediaPreference) {
                    WhatsNewMediaPreference.SHOW -> true
                    WhatsNewMediaPreference.HIDE -> false
                    WhatsNewMediaPreference.AUTHOR_DEFAULT -> shown.any { v -> v.sections.any { s -> s.entries.any { it.media?.collapsed == false } } }
                }
                val label = stringResource(R.string.whats_new_media)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.padding(start = 12.dp)) {
                    Text(label, style = mono(13, 18), color = WhatsNewPalette.secondary(), modifier = Modifier.clearAndSetSemantics {})
                    M3Switch(on, onCheckedChange = { isOn ->
                        WhatsNewPreferences.setMedia(context, if (isOn) WhatsNewMediaPreference.SHOW else WhatsNewMediaPreference.HIDE)
                        mediaOverrides.clear()
                    }, modifier = Modifier.testTag("whatsNew.mediaSwitch"), contentDescription = label)
                }
            }
        }
        Rule()
        LazyColumn(
            Modifier.weight(1f).fillMaxWidth().testTag("whatsNew.list"),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(start = 24.dp, end = 24.dp, top = 8.dp, bottom = 24.dp),
        ) {
            items(shown, key = { it.version }) { version ->
                VersionBlock(version, open = collapsed[version.version] != true,
                    onToggle = { collapsed[version.version] = collapsed[version.version] != true },
                    isMediaOpen = { media, key ->
                        mediaOverrides[key] ?: when (mediaPreference) {
                            WhatsNewMediaPreference.SHOW -> true
                            WhatsNewMediaPreference.HIDE -> false
                            WhatsNewMediaPreference.AUTHOR_DEFAULT -> !media.collapsed
                        }
                    },
                    onMediaToggle = { key, open -> mediaOverrides[key] = !open })
            }
        }
        Rule()
        // Footer
        Column(
            Modifier.fillMaxWidth().navigationBarsPadding()
                .padding(start = 24.dp, end = 24.dp, top = 12.dp, bottom = 8.dp + bottomInset),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Box(
                Modifier.fillMaxWidth().heightIn(min = 50.dp).clip(RoundedCornerShape(12.dp))
                    .background(WhatsNewPalette.accentFill)
                    .clickable(role = Role.Button, onClick = onContinue)
                    .testTag("whatsNew.continue"),
                contentAlignment = Alignment.Center,
            ) {
                Text(stringResource(if (fullMode) R.string.settings_m3_done else R.string.guide_continue), color = Color.White,
                    style = TextStyle(fontFamily = TideFonts.Sans, fontWeight = FontWeight.SemiBold, fontSize = 17.sp, lineHeight = 22.sp))
            }
            // Hidden when the sheet already lists every version.
            if (!fullMode && versions.size < allVersions.size) {
                Box(
                    Modifier.heightIn(min = 44.dp).clickable(role = Role.Button) {
                        collapsed.clear(); showingFullHistory = true
                    }.padding(horizontal = 12.dp).testTag("whatsNew.fullChangelog"),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(stringResource(R.string.whats_new_full_changelog), color = WhatsNewPalette.accentText(),
                        style = TextStyle(fontFamily = TideFonts.Sans, fontSize = 15.sp, lineHeight = 20.sp))
                }
            }
        }
    }
}

@Composable
private fun VersionBlock(
    version: ChangelogVersion,
    open: Boolean,
    onToggle: () -> Unit,
    isMediaOpen: (ChangelogMedia, String) -> Boolean,
    onMediaToggle: (String, Boolean) -> Unit,
) {
    val locale = LocalConfiguration.current.locales[0]
    val date = version.displayDate(locale)
    val label = if (date != null) stringResource(R.string.whats_new_version_date, version.version, date)
        else stringResource(R.string.whats_new_version, version.version)
    val state = stringResource(if (open) R.string.whats_new_expanded else R.string.whats_new_collapsed)
    val action = stringResource(if (open) R.string.whats_new_collapse_version else R.string.whats_new_expand_version)
    Column(Modifier.padding(top = 16.dp, bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 32.dp)
                .testTag("whatsNew.version.${version.version}")
                .clickable(role = Role.Button, onClickLabel = action, onClick = onToggle)
                .clearAndSetSemantics {
                    contentDescription = label; stateDescription = state
                    this.role = Role.Button
                    onClick(action) { onToggle(); true }
                },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(version.version, style = mono(17, 22, FontWeight.SemiBold).copy(textDirection = TextDirection.Ltr), color = WhatsNewPalette.text())
            if (date != null) Text(date, style = mono(13, 18), color = WhatsNewPalette.secondary())
            Spacer(Modifier.weight(1f))
            Text(if (open) "[-]" else "[+]", style = mono(13, 18), color = WhatsNewPalette.secondary())
        }
        if (open) {
            version.sections.forEachIndexed { sectionIndex, section ->
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    val sectionLabel = sectionLabel(section.kind)
                    Text(sectionLabel.uppercase(locale), Modifier.semantics { heading(); contentDescription = sectionLabel },
                        style = mono(12, 16, FontWeight.SemiBold).copy(letterSpacing = 1.sp), color = WhatsNewPalette.sectionColor(section.kind))
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        section.entries.forEachIndexed { entryIndex, entry ->
                            val key = "${version.version}.$sectionIndex.$entryIndex"
                            EntryRow(entry, key, isMediaOpen, onMediaToggle)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun EntryRow(entry: ChangelogEntry, key: String, isMediaOpen: (ChangelogMedia, String) -> Boolean, onMediaToggle: (String, Boolean) -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Text("-", style = mono(15, 21), color = WhatsNewPalette.secondary(), modifier = Modifier.clearAndSetSemantics {})
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(entry.text, style = TextStyle(fontFamily = TideFonts.Sans, fontSize = 15.sp, lineHeight = 21.sp), color = WhatsNewPalette.text())
            entry.media?.let { media -> MediaToggle(media, key, isMediaOpen(media, key), onMediaToggle) }
        }
    }
}

@Composable
private fun MediaToggle(media: ChangelogMedia, key: String, open: Boolean, onMediaToggle: (String, Boolean) -> Unit) {
    val label = when (media.type) {
        ChangelogMedia.Type.VIDEO -> when {
            open -> stringResource(R.string.whats_new_hide_video)
            media.duration != null -> stringResource(R.string.whats_new_show_video_duration, media.duration!!)
            else -> stringResource(R.string.whats_new_show_video)
        }
        ChangelogMedia.Type.GIF -> stringResource(if (open) R.string.whats_new_hide_gif else R.string.whats_new_show_gif)
        ChangelogMedia.Type.IMAGE -> stringResource(if (open) R.string.whats_new_hide_image else R.string.whats_new_show_image)
    }
    val state = stringResource(if (open) R.string.whats_new_expanded else R.string.whats_new_collapsed)
    Row(
        Modifier.heightIn(min = 32.dp)
            .testTag("whatsNew.mediaToggle.$key")
            .clickable(role = Role.Button) { onMediaToggle(key, open) }
            .clearAndSetSemantics {
                contentDescription = label; stateDescription = state; role = Role.Button
                onClick { onMediaToggle(key, open); true }
            },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        val style = mono(13, 18, FontWeight.Medium)
        Text(if (open) "v" else ">", style = style, color = WhatsNewPalette.accentText())
        Text(label, style = style, color = WhatsNewPalette.accentText())
    }
    if (open) MediaBox(media, Modifier.testTag("whatsNew.media.$key"))
}

// ─── Media ──────────────────────────────────────────────────────────────────

@Composable
private fun MediaBox(media: ChangelogMedia, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val file = remember(media.path) { AppChangelog.mediaFile(context, media.path) }
    val bitmap = remember(file) {
        if (media.type == ChangelogMedia.Type.IMAGE && file != null) runCatching { BitmapFactory.decodeFile(file.path) }.getOrNull() else null
    }
    val aspect = (media.aspect ?: bitmap?.let { it.width.toDouble() / it.height.coerceAtLeast(1) } ?: (16.0 / 9.0)).toFloat()
    val shape = RoundedCornerShape(10.dp)
    // Spans the text column; only a tall (portrait) item is narrower, so it stays within 300dp high.
    val maxWidth = (300f * aspect).dp
    Box(
        modifier.padding(top = 4.dp, bottom = 2.dp)
            .widthIn(max = maxWidth).fillMaxWidth()
            .heightIn(max = 300.dp)
            .aspectRatio(aspect)
            .clip(shape)
            .background(WhatsNewPalette.mediaWell(), shape)
            .border(1.dp, WhatsNewPalette.rule(), shape)
            .semantics { contentDescription = media.alt },
    ) {
        val reduceMotion = remember {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
        }
        when {
            file == null -> MissingMedia(media.alt)
            media.type == ChangelogMedia.Type.IMAGE ->
                if (bitmap != null) Image(bitmap.asImageBitmap(), media.alt, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                else MissingMedia(media.alt)
            file.extension.equals("gif", ignoreCase = true) -> AnimatedGif(file, animate = !reduceMotion)
            media.type == ChangelogMedia.Type.GIF -> ChangelogVideo(file, media.alt, looping = true, autoplay = !reduceMotion)
            else -> ChangelogVideo(file, media.alt, looping = false, autoplay = false)
        }
        Text(media.badge, Modifier.align(Alignment.TopStart).padding(8.dp)
            .background(WhatsNewPalette.text(), RoundedCornerShape(4.dp))
            .padding(horizontal = 6.dp, vertical = 2.dp).clearAndSetSemantics {},
            style = mono(11, 14, FontWeight.SemiBold).copy(letterSpacing = 0.4.sp), color = WhatsNewPalette.background())
    }
}

@Composable
private fun MissingMedia(alt: String) {
    Box(Modifier.fillMaxSize().padding(10.dp), contentAlignment = Alignment.BottomStart) {
        Text(alt, style = TextStyle(fontFamily = TideFonts.Sans, fontSize = 12.sp, lineHeight = 16.sp), color = WhatsNewPalette.secondary())
    }
}

/**
 * Inline video on a TextureView (clips to the rounded box, unlike a SurfaceView). A `video` starts
 * paused and muted behind a play control; the first tap plays it with sound, later taps pause and
 * resume. A `gif` clip loops muted on its own unless animations are off (Remove animations).
 */
@Composable
private fun ChangelogVideo(file: File, alt: String, looping: Boolean, autoplay: Boolean) {
    var playing by remember { mutableStateOf(autoplay) }
    var started by remember { mutableStateOf(autoplay) }
    val holder = remember { arrayOfNulls<MediaPlayer>(1) }
    DisposableEffect(file) { onDispose { holder[0]?.release(); holder[0] = null } }
    val playLabel = stringResource(if (looping) R.string.whats_new_play else R.string.whats_new_play_video, alt)
    Box(Modifier.fillMaxSize()) {
        AndroidView(
            factory = { ctx ->
                TextureView(ctx).apply {
                    surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                        override fun onSurfaceTextureAvailable(texture: SurfaceTexture, width: Int, height: Int) {
                            val player = MediaPlayer()
                            runCatching {
                                player.setDataSource(file.path)
                                player.setSurface(Surface(texture))
                                player.isLooping = looping
                                player.setVolume(0f, 0f)
                                player.setOnPreparedListener { if (playing) it.start() else it.seekTo(1) }
                                player.setOnCompletionListener { if (!looping) { playing = false; started = false } }
                                player.prepareAsync()
                                holder[0] = player
                            }.onFailure { player.release() }
                        }
                        override fun onSurfaceTextureSizeChanged(texture: SurfaceTexture, width: Int, height: Int) = Unit
                        override fun onSurfaceTextureDestroyed(texture: SurfaceTexture): Boolean {
                            holder[0]?.release(); holder[0] = null; return true
                        }
                        override fun onSurfaceTextureUpdated(texture: SurfaceTexture) = Unit
                    }
                }
            },
            update = { _ ->
                val player = holder[0] ?: return@AndroidView
                runCatching { if (playing && !player.isPlaying) player.start() else if (!playing && player.isPlaying) player.pause() }
            },
            modifier = Modifier.fillMaxSize().clickable(enabled = started, role = Role.Button) { playing = !playing },
        )
        if (!playing) {
            Box(
                Modifier.fillMaxSize().clickable(role = Role.Button) {
                    holder[0]?.let { player ->
                        runCatching {
                            if (!looping && !started) { player.setVolume(1f, 1f); player.seekTo(0) }
                        }
                    }
                    started = true; playing = true
                }.semantics { contentDescription = playLabel }.testTag("whatsNew.playVideo"),
                contentAlignment = Alignment.Center,
            ) { PlayButton() }
        }
    }
}

/** A dark translucent disc with a white glyph in both modes, so it reads over light and dark video frames. */
@Composable
private fun PlayButton() {
    Box(Modifier.size(52.dp).background(Color.Black.copy(alpha = 0.55f), CircleShape), contentAlignment = Alignment.Center) {
        Canvas(Modifier.size(20.dp).padding(start = 2.dp)) {
            val path = Path().apply {
                moveTo(size.width * 0.15f, 0f); lineTo(size.width, size.height / 2f); lineTo(size.width * 0.15f, size.height); close()
            }
            drawPath(path, Color.White)
        }
    }
}

/** A real `.gif`, animated with [AnimatedImageDrawable]; the first frame only when animations are off. */
@Composable
private fun AnimatedGif(file: File, animate: Boolean) {
    AndroidView(
        factory = { ctx ->
            ImageView(ctx).apply {
                scaleType = ImageView.ScaleType.FIT_CENTER
                runCatching { ImageDecoder.decodeDrawable(ImageDecoder.createSource(file)) }.getOrNull()?.let { drawable ->
                    setImageDrawable(drawable)
                    if (animate) (drawable as? AnimatedImageDrawable)?.start()
                }
            }
        },
        modifier = Modifier.fillMaxSize(),
    )
}

// ─── Palette ────────────────────────────────────────────────────────────────

private object WhatsNewPalette {
    @Composable fun background() = M3.colors.cLow
    @Composable fun text() = M3.colors.on
    @Composable fun secondary() = M3.colors.onVar
    @Composable fun rule() = M3.colors.outlineVar
    @Composable fun mediaWell() = M3.colors.cHighest
    /** Brand Tide blue (Tide `behind`): #2D5BFF light, the lighter #7C95FF in dark so accent text keeps 4.5:1. */
    @Composable fun accentText() = M3.colors.behind
    /** Button fill keeps the full-strength accent in both modes so white text stays legible. */
    val accentFill = Color(0xFF2D5BFF)
    @Composable fun fixed() = if (LocalTideColors.current.isDark) Color(0xFFF0A35E) else Color(0xFFB4500A)

    @Composable fun sectionColor(kind: ChangelogSection.Kind) = when (kind) {
        ChangelogSection.Kind.Added -> accentText()
        ChangelogSection.Kind.Fixed -> fixed()
        else -> secondary()
    }
}

/** Section headings are app chrome, so they follow the app language; entries stay as written. */
@Composable
private fun sectionLabel(kind: ChangelogSection.Kind): String = when (kind) {
    ChangelogSection.Kind.Added -> stringResource(R.string.whats_new_section_added)
    ChangelogSection.Kind.Changed -> stringResource(R.string.whats_new_section_changed)
    ChangelogSection.Kind.Fixed -> stringResource(R.string.whats_new_section_fixed)
    ChangelogSection.Kind.Removed -> stringResource(R.string.whats_new_section_removed)
    ChangelogSection.Kind.Security -> stringResource(R.string.whats_new_section_security)
    is ChangelogSection.Kind.Other -> kind.label
}

@Composable private fun Rule() = Box(Modifier.fillMaxWidth().height(1.dp).background(WhatsNewPalette.rule()))

private fun mono(size: Int, line: Int, weight: FontWeight = FontWeight.Normal) =
    TextStyle(fontFamily = TideFonts.Mono, fontWeight = weight, fontSize = size.sp, lineHeight = line.sp)

// ─── Previews ───────────────────────────────────────────────────────────────

private val previewVersions = ChangelogParser.parse(
    "## [1.1.4] - 2026-11-21\n### Added\n- After you've synced on a few different days, GitSync.md may ask for a quick rating.\n" +
        "### Changed\n- The app icon now matches GitSync.md on iPhone and iPad.\n### Fixed\n- Small fixes and improvements.\n"
).versions

@Preview(name = "What's new")
@Composable private fun WhatsNewPreview() = SyncMdTheme(darkTheme = false) {
    Box(Modifier.background(M3.colors.cLow)) { WhatsNewContent(previewVersions, false, {}, true, 0.dp) }
}

@Preview(name = "What's new · dark")
@Composable private fun WhatsNewDarkPreview() = SyncMdTheme(darkTheme = true) {
    Box(Modifier.background(M3.colors.cLow)) { WhatsNewContent(previewVersions, false, {}, true, 0.dp) }
}
