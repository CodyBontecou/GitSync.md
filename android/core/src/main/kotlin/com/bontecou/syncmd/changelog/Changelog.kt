package com.bontecou.syncmd.changelog

import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

// The app's What's New content, parsed from the bundled `CHANGELOG.md` (Keep a Changelog
// shape). Pure Kotlin so it runs in JVM unit tests. Mirrors the iOS parser
// (Sync.md/Models/Changelog.swift): same rules, same ordering, same media flags.

data class Changelog(val versions: List<ChangelogVersion>) {
    /** Every version, newest first. */
    val sortedNewestFirst: List<ChangelogVersion>
        get() = versions.sortedWith { a, b -> ChangelogVersionOrder.compare(b.version, a.version) }

    /**
     * The full history (Settings and "Full changelog"): every version up to and including
     * [currentVersion], newest first. Entries for a version that hasn't shipped in this build
     * (written ahead of a release) stay hidden, as they do on the launch sheet.
     */
    fun versionsForHistory(currentVersion: String): List<ChangelogVersion> =
        sortedNewestFirst.filter { ChangelogVersionOrder.compare(it.version, currentVersion) <= 0 }

    /**
     * Versions newer than [lastSeen], up to and including [currentVersion], newest first.
     * With no [lastSeen] (an install that predates the seen-version key) only
     * [currentVersion] is returned.
     */
    fun versionsForLaunch(lastSeen: String?, currentVersion: String): List<ChangelogVersion> =
        sortedNewestFirst.filter { entry ->
            if (ChangelogVersionOrder.compare(entry.version, currentVersion) > 0) return@filter false
            if (lastSeen == null) ChangelogVersionOrder.compare(entry.version, currentVersion) == 0
            else ChangelogVersionOrder.compare(entry.version, lastSeen) > 0
        }
}

data class ChangelogVersion(
    /** Version string as written, e.g. "1.1.4" or "3.0". */
    val version: String,
    /** `YYYY-MM-DD` as written in the heading, if any. */
    val date: String?,
    val sections: List<ChangelogSection>,
) {
    val hasMedia: Boolean get() = sections.any { section -> section.entries.any { it.media != null } }

    /** "Nov 30, 2026" in [locale], or the raw date when it doesn't parse, or null without one. */
    fun displayDate(locale: Locale = Locale.getDefault()): String? {
        val raw = date ?: return null
        return runCatching {
            LocalDate.parse(raw).format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale))
        }.getOrDefault(raw)
    }
}

data class ChangelogSection(val kind: Kind, val entries: List<ChangelogEntry>) {
    sealed class Kind(val rank: Int, val label: String) {
        object Added : Kind(0, "Added")
        object Changed : Kind(1, "Changed")
        object Fixed : Kind(2, "Fixed")
        object Removed : Kind(3, "Removed")
        object Security : Kind(4, "Security")
        data class Other(val name: String) : Kind(5, name)

        override fun toString(): String = label

        companion object {
            fun fromHeading(heading: String): Kind = when (heading.trim().lowercase()) {
                "added", "new", "new features", "features" -> Added
                "changed", "improved", "improvements" -> Changed
                "fixed", "fixes", "bug fixes" -> Fixed
                "removed" -> Removed
                "security" -> Security
                else -> Other(heading.trim())
            }
        }
    }
}

data class ChangelogEntry(val text: String, val media: ChangelogMedia? = null)

data class ChangelogMedia(
    val type: Type,
    /** Resource path as written, e.g. `changelog-media/4.1.0.mp4`. */
    val path: String,
    val alt: String,
    /** Author default: the media starts closed. */
    val collapsed: Boolean,
    /** Width / height, from `aspect=W:H`. */
    val aspect: Double?,
    /** Display duration, from `duration=0:14`. */
    val duration: String?,
) {
    enum class Type(val badge: String) {
        IMAGE("IMAGE"), GIF("GIF"), VIDEO("VIDEO");

        companion object {
            fun fromFlag(flag: String): Type? = when (flag) {
                "image" -> IMAGE
                "gif" -> GIF
                "video" -> VIDEO
                else -> null
            }
        }
    }

    /** "VIDEO 0:14", "GIF", "IMAGE". */
    val badge: String get() = if (type == Type.VIDEO && duration != null) "VIDEO $duration" else type.badge
}

object ChangelogParser {
    fun parse(markdown: String): Changelog {
        val versions = mutableListOf<ChangelogVersion>()
        var current: MutableVersion? = null
        var skippingVersion = false
        var sectionKind: ChangelogSection.Kind? = null
        var entryText: StringBuilder? = null
        var entryMedia: ChangelogMedia? = null
        var inFence = false

        fun flushEntry() {
            val raw = entryText ?: return
            entryText = null
            val media = entryMedia
            entryMedia = null
            val text = cleanText(raw.toString())
            val version = current ?: return
            if (text.isEmpty()) return
            val kind = sectionKind ?: ChangelogSection.Kind.Changed
            version.sections.getOrPut(kind) { mutableListOf() }.add(ChangelogEntry(text, media))
        }

        fun flushVersion() {
            flushEntry()
            current?.let { finished ->
                val sections = finished.sections.entries
                    .map { ChangelogSection(it.key, it.value.toList()) }
                    .sortedBy { it.kind.rank }
                if (sections.isNotEmpty()) versions += ChangelogVersion(finished.version, finished.date, sections)
            }
            current = null
            sectionKind = null
        }

        for (rawLine in markdown.replace("\r\n", "\n").split("\n")) {
            val trimmed = rawLine.trim(' ', '\t')

            if (trimmed.startsWith("```")) { inFence = !inFence; continue }
            if (inFence) continue

            if (trimmed.startsWith("## ")) {
                flushVersion()
                val heading = parseVersionHeading(trimmed.drop(3))
                if (heading != null) {
                    skippingVersion = false
                    current = MutableVersion(heading.first, heading.second)
                } else {
                    // `## [Unreleased]` or any heading that isn't a version.
                    skippingVersion = true
                }
                continue
            }
            if (trimmed.startsWith("# ")) { flushVersion(); skippingVersion = true; continue }
            if (skippingVersion || current == null) continue

            if (trimmed.startsWith("### ")) {
                flushEntry()
                sectionKind = ChangelogSection.Kind.fromHeading(trimmed.drop(4))
                continue
            }
            if (trimmed.isEmpty()) { flushEntry(); continue }

            if (rawLine.startsWith("- ") || rawLine.startsWith("* ")) {
                flushEntry()
                entryText = StringBuilder(trimmed.drop(2))
                continue
            }

            val text = entryText ?: continue
            if (trimmed.startsWith("![")) {
                val media = parseMedia(trimmed)
                if (media != null) {
                    if (entryMedia == null) entryMedia = media
                    continue
                }
            }
            // Wrapped continuation of the bullet's text.
            text.append(' ').append(trimmed)
        }
        flushVersion()
        return Changelog(versions)
    }

    private class MutableVersion(val version: String, val date: String?) {
        val sections = LinkedHashMap<ChangelogSection.Kind, MutableList<ChangelogEntry>>()
    }

    // ── Headings ──

    private val datePattern = Regex("""^\d{4}-\d{2}-\d{2}""")

    /** `[3.0.4] - 2026-11-30`, `3.0.4 - 2026-11-30`, `[3.0.4]` or `v3.0.4` → (version, date). */
    fun parseVersionHeading(heading: String): Pair<String, String?>? {
        var rest = heading.trim()
        var version: String
        if (rest.startsWith("[")) {
            val close = rest.indexOf(']')
            if (close < 0) return null
            version = rest.substring(1, close)
            rest = rest.substring(close + 1)
            // `[3.0.4](https://…compare…)` link form.
            if (rest.startsWith("(")) {
                val paren = rest.indexOf(')')
                if (paren >= 0) rest = rest.substring(paren + 1)
            }
        } else {
            val parts = rest.split(" ", limit = 2)
            version = parts.firstOrNull().orEmpty()
            rest = if (parts.size > 1) parts[1] else ""
        }
        version = version.trim()
        if (version.lowercase().startsWith("v")) version = version.drop(1)
        if (version.firstOrNull()?.isDigit() != true) return null

        val dateText = rest.trim(' ', '-', '–', '—')
        return version to datePattern.find(dateText)?.value
    }

    // ── Media ──

    private val mediaPattern = Regex("""^!\[([^\]]*)\]\(\s*([^\s)"]+)(?:\s+"([^"]*)")?\s*\)""")

    fun parseMedia(line: String): ChangelogMedia? {
        val match = mediaPattern.find(line) ?: return null
        val path = match.groupValues[2]
        if (path.isEmpty()) return null
        val alt = match.groupValues[1].trim()
        val flags = match.groupValues[3].split(" ").filter { it.isNotEmpty() }

        var type: ChangelogMedia.Type? = null
        var collapsed = false
        var aspect: Double? = null
        var duration: String? = null
        for (flag in flags) {
            val lower = flag.lowercase()
            val explicit = ChangelogMedia.Type.fromFlag(lower)
            when {
                explicit != null -> type = explicit
                lower == "collapsed" -> collapsed = true
                lower.startsWith("aspect=") -> aspect = parseAspect(lower.removePrefix("aspect="))
                lower.startsWith("duration=") -> duration = flag.drop("duration=".length).ifEmpty { null }
            }
        }
        return ChangelogMedia(type ?: inferType(path), path, alt, collapsed, aspect, duration)
    }

    fun inferType(path: String): ChangelogMedia.Type = when (path.substringAfterLast('.', "").lowercase()) {
        "mp4", "mov", "m4v" -> ChangelogMedia.Type.VIDEO
        "gif" -> ChangelogMedia.Type.GIF
        else -> ChangelogMedia.Type.IMAGE
    }

    private fun parseAspect(value: String): Double? {
        val parts = value.split(':', '/')
        if (parts.size == 2) {
            val w = parts[0].toDoubleOrNull()
            val h = parts[1].toDoubleOrNull()
            if (w != null && h != null && w > 0 && h > 0) return w / h
        }
        if (parts.size == 1) parts[0].toDoubleOrNull()?.takeIf { it > 0 }?.let { return it }
        return null
    }

    // ── Text ──

    // ` (#452)`, ` (#452, #460)`, ` ([#452](https://…))`
    private val prRefPattern = Regex("""\s*\((?:\s*\[?#\d+\]?(?:\([^)]*\))?\s*,?)+\)""")
    private val linkPattern = Regex("""(?<!!)\[([^\]]+)\]\([^)]*\)""")
    private val whitespace = Regex("""\s+""")

    fun cleanText(text: String): String = text
        .replace(prRefPattern, "")
        .replace(linkPattern, "$1")
        .replace("`", "")
        .replace("**", "")
        .replace(whitespace, " ")
        .trim()
}

object ChangelogVersionOrder {
    /** Numeric, component-wise comparison: "3.0" < "3.0.1" < "3.0.10"; "1.1.4-debug" == "1.1.4". */
    fun compare(lhs: String, rhs: String): Int {
        val a = components(lhs)
        val b = components(rhs)
        for (i in 0 until maxOf(a.size, b.size)) {
            val x = a.getOrElse(i) { 0 }
            val y = b.getOrElse(i) { 0 }
            if (x != y) return x.compareTo(y)
        }
        return 0
    }

    private fun components(version: String): List<Int> =
        version.split(".").map { part -> part.takeWhile { it.isDigit() }.toIntOrNull() ?: 0 }
}

/**
 * `CHANGELOG.<lang>.md` for the first preferred language that has one (full tag such as
 * `pt-BR`, then the base language `pt`), else `CHANGELOG.md`. English stops the search.
 */
fun changelogFileName(preferredLanguages: List<String>, exists: (String) -> Boolean): String {
    for (language in preferredLanguages) {
        val full = language.replace('_', '-')
        val base = full.substringBefore('-')
        for (candidate in listOf(full, base)) {
            if (candidate.isEmpty() || candidate.equals("en", ignoreCase = true)) continue
            val name = "CHANGELOG.$candidate.md"
            if (exists(name)) return name
        }
        if (base.equals("en", ignoreCase = true)) break
    }
    return "CHANGELOG.md"
}
