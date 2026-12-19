package com.bontecou.syncmd.changelog

import android.content.Context
import androidx.core.os.ConfigurationCompat
import com.bontecou.syncmd.BuildConfig
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File

/**
 * What's New content: the bundled `android/CHANGELOG.android.md` (packaged into
 * `assets/changelog/CHANGELOG.md` by app/build.gradle.kts) parsed with the shared
 * [ChangelogParser]. A localized `CHANGELOG.android.<lang>.md` wins over English when one ships.
 *
 * The "show once after an update" trigger stays in [com.bontecou.syncmd.onboarding.AppGuideStore]
 * (`notes_seen`); this object only decides what the sheet lists.
 */
object AppChangelog {
    const val ASSET_DIR = "changelog"
    /** DEBUG-only fixture: the iPhone app's Sync.md/CHANGELOG.md and its video (debug assets only). */
    const val IOS_FIXTURE_DIR = "changelog-fixtures/ios"

    private val fixture = MutableStateFlow<String?>(null)
    private val cache = HashMap<String, Changelog>()

    /** DEBUG QA: read the changelog from [dir] (e.g. [IOS_FIXTURE_DIR]) for the rest of this process. */
    fun useFixture(dir: String?) {
        if (!BuildConfig.DEBUG) return
        fixture.value = dir
    }

    private val directory: String get() = fixture.value ?: ASSET_DIR

    @Synchronized
    fun changelog(context: Context): Changelog {
        val dir = directory
        cache[dir]?.let { return it }
        val assets = context.applicationContext.assets
        val names = runCatching { assets.list(dir)?.toSet() }.getOrNull().orEmpty()
        val languages = ConfigurationCompat.getLocales(context.resources.configuration).let { list ->
            (0 until list.size()).mapNotNull { list[it]?.toLanguageTag() }
        }
        val name = changelogFileName(languages) { it in names }
        val parsed = runCatching {
            assets.open("$dir/$name").bufferedReader().use { ChangelogParser.parse(it.readText()) }
        }.getOrElse { Changelog(emptyList()) }
        cache[dir] = parsed
        return parsed
    }

    /** Every version up to the running one, newest first (Settings and "Full changelog"). */
    fun allVersions(context: Context): List<ChangelogVersion> =
        changelog(context).versionsForHistory(currentVersion(context))

    /** The running version; with the iOS fixture, the fixture's newest version. */
    fun currentVersion(context: Context): String =
        if (fixture.value != null) changelog(context).sortedNewestFirst.firstOrNull()?.version ?: BuildConfig.VERSION_NAME
        else BuildConfig.VERSION_NAME

    /** Versions to show after an update: newer than [lastSeen], up to the running version. */
    fun launchVersions(context: Context, lastSeen: String?): List<ChangelogVersion> =
        changelog(context).versionsForLaunch(lastSeen, currentVersion(context))

    /**
     * A local file for a media path from CHANGELOG.md. MediaPlayer and the image decoders want a
     * file, so the asset is copied once into the cache. The Gradle copy flattens folders, so the
     * file name is the lookup key.
     */
    fun mediaFile(context: Context, path: String): File? {
        val name = path.substringAfterLast('/')
        if (name.isEmpty() || name.startsWith(".")) return null
        val target = File(context.cacheDir, "changelog-media/${directory.replace('/', '_')}/$name")
        if (target.isFile && target.length() > 0) return target
        return runCatching {
            target.parentFile?.mkdirs()
            context.assets.open("$directory/$name").use { input -> target.outputStream().use { input.copyTo(it) } }
            target
        }.getOrNull()
    }
}

/**
 * The viewer's Media switch. Unset follows each entry's author default (`collapsed` flag); once
 * flipped it overrides every item. Same values as iOS `whatsNew.mediaPreference`.
 */
enum class WhatsNewMediaPreference { AUTHOR_DEFAULT, SHOW, HIDE }

object WhatsNewPreferences {
    private const val PREFS = "whats_new"
    private const val MEDIA = "media_preference"
    private val media = MutableStateFlow<WhatsNewMediaPreference?>(null)

    fun media(context: Context): StateFlow<WhatsNewMediaPreference?> {
        if (media.value == null) media.value = read(context)
        return media.asStateFlow()
    }

    fun setMedia(context: Context, value: WhatsNewMediaPreference) {
        val editor = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
        when (value) {
            WhatsNewMediaPreference.AUTHOR_DEFAULT -> editor.remove(MEDIA)
            WhatsNewMediaPreference.SHOW -> editor.putString(MEDIA, "show")
            WhatsNewMediaPreference.HIDE -> editor.putString(MEDIA, "hide")
        }
        editor.apply()
        media.value = value
    }

    private fun read(context: Context) =
        when (context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(MEDIA, null)) {
            "show" -> WhatsNewMediaPreference.SHOW
            "hide" -> WhatsNewMediaPreference.HIDE
            else -> WhatsNewMediaPreference.AUTHOR_DEFAULT
        }
}
