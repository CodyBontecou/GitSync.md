package com.bontecou.syncmd.changelog

import com.bontecou.syncmd.changelog.ChangelogSection.Kind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Locale

/** Same cases as the iOS SyncMDTests/ChangelogParserTests.swift. */
class ChangelogParserTest {
    private val sample = """
        # Changelog

        Intro text that is not an entry.
        - Not an entry either: no version heading yet.

        ## [Unreleased]
        ### Added
        - Work in progress that must never show.

        ## [4.1.0] - 2026-11-30
        ### Fixed
        - Fixed thing (#452)
        ### Added
        - One line of plain text per change.
          ![Turning on Clinical Records](changelog-media/4.1.0-clinical.mp4 "video collapsed aspect=9:16 duration=0:14")
        - A wrapped entry that continues
          on the next line with [a link](https://example.com) and `code`.
        ### Changed
        - Changed thing ([#460](https://github.com/o/r/pull/460))

        ## [4.0.2] - 2026-11-29
        ### New Features
        - Typing a pattern.
          ![Pattern preview](pattern.mp4 "gif aspect=16:10")
          ![Second media is ignored](other.png)
        ### Security
        - Security note.
        ### Removed
        - Removed note.

        ## 3.0 - 2026-11-06
        ### Changed
        - Redesign.
          ![Screen](screen.png "collapsed")
    """.trimIndent()

    private fun allEntries(changelog: Changelog) = changelog.versions.flatMap { it.sections }.flatMap { it.entries }

    @Test fun parsesVersionsAndSkipsUnreleased() {
        val changelog = ChangelogParser.parse(sample)
        assertEquals(listOf("4.1.0", "4.0.2", "3.0"), changelog.versions.map { it.version })
        assertEquals("2026-11-30", changelog.versions[0].date)
        assertFalse(allEntries(changelog).any { it.text.contains("Work in progress") })
        assertFalse(allEntries(changelog).any { it.text.contains("Not an entry") })
    }

    @Test fun sectionsAreOrderedAddedChangedFixedThenOthers() {
        val changelog = ChangelogParser.parse(sample)
        assertEquals(listOf(Kind.Added, Kind.Changed, Kind.Fixed), changelog.versions[0].sections.map { it.kind })
        // "New Features" maps to Added; Removed and Security follow Fixed.
        assertEquals(listOf(Kind.Added, Kind.Removed, Kind.Security), changelog.versions[1].sections.map { it.kind })
    }

    @Test fun multiLineEntriesAreJoinedAndCleaned() {
        val added = ChangelogParser.parse(sample).versions[0].sections[0]
        assertEquals(2, added.entries.size)
        assertEquals("One line of plain text per change.", added.entries[0].text)
        assertEquals("A wrapped entry that continues on the next line with a link and code.", added.entries[1].text)
    }

    @Test fun stripsPullRequestReferences() {
        val sections = ChangelogParser.parse(sample).versions[0].sections
        assertEquals("Changed thing", sections[1].entries[0].text)
        assertEquals("Fixed thing", sections[2].entries[0].text)
        assertEquals("Pull works now", ChangelogParser.cleanText("Pull works (#12, #13) now"))
        assertEquals("Keeps (parenthetical) text", ChangelogParser.cleanText("Keeps (parenthetical) text"))
    }

    @Test fun mediaFlags() {
        val versions = ChangelogParser.parse(sample).versions
        val video = versions[0].sections[0].entries[0].media!!
        assertEquals(ChangelogMedia.Type.VIDEO, video.type)
        assertEquals("changelog-media/4.1.0-clinical.mp4", video.path)
        assertEquals("Turning on Clinical Records", video.alt)
        assertTrue(video.collapsed)
        assertEquals(9.0 / 16.0, video.aspect!!, 0.0001)
        assertEquals("0:14", video.duration)
        assertEquals("VIDEO 0:14", video.badge)

        // `gif` tag on an mp4; at most one media per entry.
        val gif = versions[1].sections[0].entries[0].media!!
        assertEquals(ChangelogMedia.Type.GIF, gif.type)
        assertEquals("pattern.mp4", gif.path)
        assertFalse(gif.collapsed)
        assertEquals(1.6, gif.aspect!!, 0.0001)
        assertNull(gif.duration)

        // Type inferred from the extension.
        val image = versions[2].sections[0].entries[0].media!!
        assertEquals(ChangelogMedia.Type.IMAGE, image.type)
        assertTrue(image.collapsed)
        assertNull(image.aspect)
        assertEquals(ChangelogMedia.Type.GIF, ChangelogParser.inferType("a.gif"))
        assertEquals(ChangelogMedia.Type.VIDEO, ChangelogParser.inferType("a.mov"))
    }

    @Test fun malformedInputDoesNotCrash() {
        val inputs = listOf(
            "",
            "## [",
            "## []\n- x",
            "## [1.0] - not a date\n- entry without section",
            "### Added\n- orphan entry",
            "## [1.0]\n### Added\n  ![broken](\n- ![](\"\")\n-\n- \n",
            "## [2.0]\n```\n## [9.9]\n- inside a fence\n```\n### Fixed\n- real",
            "## [1.0]\n- a\n  ![x](y \"aspect=0:0 duration=\")\n".repeat(50),
        )
        for (input in inputs) ChangelogParser.parse(input)

        val undated = ChangelogParser.parse("## [1.0] - not a date\n- entry without section")
        assertNull(undated.versions.first().date)
        assertEquals(Kind.Changed, undated.versions.first().sections.first().kind)

        val fenced = ChangelogParser.parse("## [2.0]\n```\n## [9.9]\n- inside a fence\n```\n### Fixed\n- real")
        assertEquals(listOf("2.0"), fenced.versions.map { it.version })
        assertEquals(listOf("real"), fenced.versions.first().sections.first().entries.map { it.text })

        val zeroAspect = ChangelogParser.parse("## [1.0]\n- a\n  ![x](y.mp4 \"aspect=0:0 duration=\")")
        assertNull(zeroAspect.versions.first().sections.first().entries.first().media?.aspect)
    }

    @Test fun versionOrderingAndLaunchSelection() {
        assertEquals(0, ChangelogVersionOrder.compare("3.0", "3.0.0"))
        assertTrue(ChangelogVersionOrder.compare("3.0", "3.0.1") < 0)
        assertTrue(ChangelogVersionOrder.compare("3.0.10", "3.0.9") > 0)
        // Debug builds carry a "-debug" versionName suffix.
        assertEquals(0, ChangelogVersionOrder.compare("1.1.4-debug", "1.1.4"))

        val changelog = ChangelogParser.parse(
            "## [3.0.4] - 2026-11-30\n- d\n## [3.0.3] - 2026-11-22\n- c\n## [3.0] - 2026-11-06\n- b\n## [2.5.1] - 2026-07-01\n- a"
        )
        assertEquals(listOf("3.0.4", "3.0.3", "3.0"), changelog.versionsForLaunch("2.5.1", "3.0.4").map { it.version })
        assertEquals(emptyList<String>(), changelog.versionsForLaunch("3.0.3", "3.0.3").map { it.version })
        // Newer changelog entries than the running app never show.
        assertEquals(listOf("3.0.3"), changelog.versionsForLaunch("3.0", "3.0.3").map { it.version })
        // No seen version (pre-key install with app data): only the running version.
        assertEquals(listOf("3.0.4"), changelog.versionsForLaunch(null, "3.0.4").map { it.version })
        assertEquals(emptyList<String>(), changelog.versionsForLaunch(null, "3.0.5").map { it.version })
    }

    /** Launch sheet and full history agree: nothing newer than the running version, in either. */
    @Test fun historyHidesVersionsNewerThanTheRunningApp() {
        val changelog = ChangelogParser.parse(
            "## [Unreleased]\n- u\n## [1.2.0] - 2026-12-10\n- next\n## [1.1.4] - 2026-11-21\n- d\n## [1.1.3] - 2026-11-16\n- c\n## [1.1.0] - 2026-11-03\n- a"
        )
        assertEquals(listOf("1.1.4", "1.1.3", "1.1.0"), changelog.versionsForHistory("1.1.4").map { it.version })
        assertEquals(listOf("1.1.4", "1.1.3", "1.1.0"), changelog.versionsForHistory("1.1.4-debug").map { it.version })
        assertEquals(listOf("1.1.3", "1.1.0"), changelog.versionsForHistory("1.1.3").map { it.version })
        assertEquals(listOf("1.2.0", "1.1.4", "1.1.3", "1.1.0"), changelog.versionsForHistory("1.2.0").map { it.version })
        assertEquals(emptyList<String>(), changelog.versionsForHistory("1.0").map { it.version })
        // The launch sheet is always a subset of the history for the same running version.
        for (current in listOf("1.1.0", "1.1.3", "1.1.4", "1.2.0")) {
            for (seen in listOf(null, "1.0", "1.1.0", "1.1.3")) {
                val history = changelog.versionsForHistory(current).map { it.version }
                val launch = changelog.versionsForLaunch(seen, current).map { it.version }
                assertTrue("$seen -> $current: $launch not in $history", history.containsAll(launch))
            }
        }
        assertEquals(listOf("1.1.4"), changelog.versionsForLaunch("1.1.3", "1.1.4").map { it.version })
    }

    @Test fun displayDate() {
        val version = ChangelogParser.parse("## [1.0] - 2026-11-30\n- a").versions.first()
        assertEquals("Nov 30, 2026", version.displayDate(Locale.US))
    }

    @Test fun localizedFilePicksPreferredLanguageWithEnglishFallback() {
        val present = setOf("CHANGELOG.de.md", "CHANGELOG.pt-BR.md")
        assertEquals("CHANGELOG.de.md", changelogFileName(listOf("de-DE")) { it in present })
        assertEquals("CHANGELOG.pt-BR.md", changelogFileName(listOf("pt_BR")) { it in present })
        assertEquals("CHANGELOG.md", changelogFileName(listOf("fr-FR")) { it in present })
        // English first wins over a later language that has a translation.
        assertEquals("CHANGELOG.md", changelogFileName(listOf("en-US", "de-DE")) { it in present })
    }

    /**
     * The Android app's own changelog (packaged by app/build.gradle.kts) parses, has no Unreleased
     * section and has an entry for the app's versionName. Notes for a release go straight under
     * `## [X.Y.Z]` (date optional); the app hides them until it runs that version. CI checks the same
     * with scripts/check_changelog_versions.py.
     */
    @Test fun androidChangelogParses() {
        val file = listOf(File("../CHANGELOG.android.md"), File("CHANGELOG.android.md"), File("android/CHANGELOG.android.md")).firstOrNull { it.isFile }
        assertNotNull("android/CHANGELOG.android.md not found from ${File(".").absolutePath}", file)
        val text = file!!.readText()
        val changelog = ChangelogParser.parse(text)
        assertTrue(changelog.versions.size >= 3)
        assertFalse(changelog.versions.any { it.version.equals("unreleased", ignoreCase = true) })
        assertFalse(
            "CHANGELOG.android.md has an `## [Unreleased]` heading; move its notes under `## [X.Y.Z]`",
            Regex("^##\\s+\\[?unreleased", setOf(RegexOption.IGNORE_CASE, RegexOption.MULTILINE)).containsMatchIn(text),
        )

        val gradle = File(file.absoluteFile.parentFile, "app/build.gradle.kts")
        val versionName = Regex("^\\s*versionName\\s*=\\s*\"([^\"]+)\"", RegexOption.MULTILINE)
            .find(gradle.readText())?.groupValues?.get(1)
        assertNotNull("versionName not found in ${gradle.path}", versionName)
        assertTrue(
            "CHANGELOG.android.md has no `## [$versionName]` entry; add release notes for $versionName (date optional)",
            changelog.versions.any { ChangelogVersionOrder.compare(it.version, versionName!!) == 0 },
        )
    }
}
