package com.bontecou.syncmd.services.git

import com.bontecou.syncmd.services.git.CommitMessageSuggester.Change
import com.bontecou.syncmd.services.git.CommitMessageSuggester.File
import java.time.LocalDate
import org.junit.Test
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse

/** Mirrors the iOS `CommitMessageSuggester` cases (SyncMDTests: TideGitWorkTests) and the rules around them. */
class CommitMessageSuggesterTest {
    private fun f(path: String, change: Change, added: Int = 0, removed: Int = 0) = File(path, change, added, removed)

    @Test fun dailyNoteAndRefine() {
        val s = CommitMessageSuggester.suggest(
            listOf(f("daily/2026-11-01.md", Change.ADDED, 42), f("ideas/voice-memo-pipeline.md", Change.MODIFIED, 8, 3)),
            now = LocalDate.of(2026, 11, 1),
        )
        assertEquals("Add Nov 1 daily note, refine voice memo pipeline", s.primary)
        assertEquals("vault backup: Nov 1", s.alternatives.first())
        assertEquals(2, s.alternatives.size)
    }

    @Test fun verbsForDeleteAndUpdate() {
        assertEquals("Remove old inbox", CommitMessageSuggester.message(listOf(f("old-inbox.md", Change.DELETED, removed = 17))))
        assertEquals("Update README", CommitMessageSuggester.message(listOf(f("notes/README.md", Change.MODIFIED, 2))))
        assertEquals("Rename ideas", CommitMessageSuggester.message(listOf(f("ideas.md", Change.RENAMED))))
    }

    @Test fun dottedDateWithoutExtensionKeepsItsDate() {
        assertEquals(
            CommitMessageSuggester.subject(f("standup 2026.11.07", Change.ADDED)),
            CommitMessageSuggester.subject(f("standup 2026.11.07.md", Change.ADDED)),
        )
        assertFalse(CommitMessageSuggester.message(listOf(f("standup 2026.11.07", Change.ADDED))).endsWith("2026.11"))
    }

    @Test fun dateStemsPickTheNoteKindFromTheFolder() {
        assertEquals("Nov 1 daily note", CommitMessageSuggester.subject(f("daily/2026-11-01.md", Change.ADDED)))
        assertEquals("Nov 1 daily note", CommitMessageSuggester.subject(f("2026_11_01.md", Change.ADDED)))
        assertEquals("Nov 1 daily note", CommitMessageSuggester.subject(f("20261101.md", Change.ADDED)))
        assertEquals("Nov 1 weekly note", CommitMessageSuggester.subject(f("Weekly/2026-11-01.md", Change.ADDED)))
        assertEquals("Nov 1 monthly note", CommitMessageSuggester.subject(f("notes/months/2026-11-01.md", Change.ADDED)))
    }

    @Test fun stemsAreHumanized() {
        assertEquals("voice memo pipeline", CommitMessageSuggester.subject(f("Voice_Memo-pipeline.md", Change.ADDED)).lowercase())
        assertEquals("README", CommitMessageSuggester.subject(f("README.md", Change.ADDED)))
        assertEquals("ideas", CommitMessageSuggester.subject(f("Ideas.md", Change.ADDED)))
        assertEquals("meeting notes", CommitMessageSuggester.subject(f("Meeting-Notes.md", Change.ADDED)))
        assertEquals("v1.2", CommitMessageSuggester.subject(f("v1.2", Change.ADDED)))
    }

    @Test fun moreThanThreeOfOneKindAreGrouped() {
        val files = (1..5).map { f("daily/n$it.md", Change.MODIFIED, 1) }
        assertEquals("Update 5 notes in daily/", CommitMessageSuggester.message(files))
        val mixed = (1..5).map { f("f$it/n.md", Change.ADDED) }
        assertEquals("Add 5 notes", CommitMessageSuggester.message(mixed))
    }

    @Test fun mixedKindsAreCappedWithAndMore() {
        val files = listOf(
            f("a.md", Change.ADDED, 1), f("b.md", Change.ADDED, 1), f("c.md", Change.MODIFIED, 1),
            f("d.md", Change.DELETED, 1), f("e.md", Change.DELETED, 1),
        )
        assertEquals("Add a, add b, update c and 2 more", CommitMessageSuggester.message(files))
    }

    @Test fun longClausesStopAfterTwo() {
        val files = listOf(
            f("a-very-long-note-name-number-one.md", Change.ADDED, 9),
            f("a-very-long-note-name-number-two.md", Change.ADDED, 8),
            f("a-very-long-note-name-number-three.md", Change.ADDED, 7),
            f("x.md", Change.MODIFIED, 1),
        )
        assertEquals(
            "Add a very long note name number one, add a very long note name number two and 2 more",
            CommitMessageSuggester.message(files.take(3) + f("y.md", Change.MODIFIED, 1)).let { it },
        )
    }

    @Test fun orderIsKindThenChurn() {
        val files = listOf(f("small.md", Change.MODIFIED, 1), f("big.md", Change.MODIFIED, 50), f("new.md", Change.ADDED, 1))
        assertEquals("Add new, update big, update small", CommitMessageSuggester.message(files))
    }

    @Test fun alternativesAreDeduplicatedAndCapped() {
        val none = CommitMessageSuggester.suggest(emptyList(), now = LocalDate.of(2026, 11, 1))
        assertEquals("Update notes", none.primary)
        assertEquals(listOf("vault backup: Nov 1"), none.alternatives)
        val one = CommitMessageSuggester.suggest(listOf(f("a.md", Change.MODIFIED, 1)), now = LocalDate.of(2026, 11, 1))
        assertEquals("Update a", one.primary)
        assertEquals(listOf("vault backup: Nov 1", "Update notes"), one.alternatives)
    }
}
