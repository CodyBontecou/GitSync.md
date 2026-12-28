package com.bontecou.syncmd.ui.screens

import com.google.common.truth.Truth.assertThat
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import org.junit.Test

/** Golden output for iOS NewFileSheet.body(for:title:now:) with the same input. */
class NewNoteTemplateTest {
    private val now = Calendar.getInstance(TimeZone.getDefault()).apply { clear(); set(2026, Calendar.DECEMBER, 23, 9, 5) }.time

    @Test fun `idea note matches iOS byte for byte`() {
        assertThat(ideaNoteBody("my-big_idea", now)).isEqualTo(
            "# My big idea\n\ncreated: 2026-12-23\ntags: #idea\n\n## The idea\n\n\n## Why it matters\n\n\n## Next step\n- [ ]\n",
        )
    }

    @Test fun `idea heading handles empty and already capitalized titles`() {
        assertThat(ideaNoteBody("", now)).startsWith("# \n\ncreated: 2026-12-23\n")
        assertThat(ideaNoteBody("Plan_B", now)).startsWith("# Plan B\n\n")
    }

    @Test fun `today heading uses the best pattern for EEEEMMMd`() {
        val skeletons = mutableListOf<String>()
        val us = todayNoteBody(Locale.US, now) { _, s -> skeletons += s; "EEEE, MMM d" }
        assertThat(us).isEqualTo("# Wednesday, Dec 23\n\n")
        assertThat(skeletons).containsExactly("EEEEMMMd")
        assertThat(todayNoteBody(Locale.GERMANY, now) { _, _ -> "EEEE, d. MMM" }).isEqualTo("# Mittwoch, 23. Dez.\n\n")
    }
}
