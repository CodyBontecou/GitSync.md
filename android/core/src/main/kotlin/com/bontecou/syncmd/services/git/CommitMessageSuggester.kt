package com.bontecou.syncmd.services.git

import java.text.BreakIterator
import java.time.LocalDate
import java.time.format.DateTimeFormatter
import java.util.Locale

/**
 * Writes a commit message from the changed paths alone, on device, with no network:
 * "Add Nov 1 daily note, refine voice memo pipeline". A port of iOS `CommitMessageSuggester`;
 * the rules and the outputs must stay identical (pinned by `CommitMessageSuggesterTest`).
 */
object CommitMessageSuggester {
    enum class Change { ADDED, MODIFIED, DELETED, RENAMED }

    data class File(
        val path: String,
        val change: Change,
        val added: Int = 0,
        val removed: Int = 0,
        val oldPath: String? = null,
    )

    data class Suggestion(val primary: String, val alternatives: List<String>)

    /** The user-visible words, supplied by the caller so the app can localize them. */
    interface Strings {
        fun verb(kind: Verb): String
        fun note(kind: NoteKind): String
        fun shortDate(date: LocalDate): String
        fun update(subject: String): String
        fun updateNotes(): String
        fun backup(day: String): String
        fun notes(count: Int): String
        fun inFolder(folder: String): String
        fun andMore(count: Int): String
    }

    enum class Verb { ADD, UPDATE, REFINE, REMOVE, RENAME }
    enum class NoteKind { DAILY, WEEKLY, MONTHLY }

    /** English words and "MMM d" dates: the base language, and what the table tests use. */
    class EnglishStrings(private val locale: Locale = Locale.US) : Strings {
        override fun verb(kind: Verb) = kind.name.lowercase()
        override fun note(kind: NoteKind) = kind.name.lowercase() + " note"
        override fun shortDate(date: LocalDate): String = date.format(DateTimeFormatter.ofPattern("MMM d", locale))
        override fun update(subject: String) = "Update $subject"
        override fun updateNotes() = "Update notes"
        override fun backup(day: String) = "vault backup: $day"
        override fun notes(count: Int) = "$count notes"
        override fun inFolder(folder: String) = "in $folder/"
        override fun andMore(count: Int) = "and $count more"
    }

    private const val MAX_TEXT = 64

    fun suggest(files: List<File>, now: LocalDate = LocalDate.now(), strings: Strings = EnglishStrings()): Suggestion {
        val day = strings.shortDate(now)
        val fallback = if (files.size == 1) strings.update(subject(files[0], strings)) else strings.updateNotes()
        val primary = if (files.isEmpty()) fallback else message(files, strings)
        val alternatives = mutableListOf<String>()
        for (candidate in listOf(strings.backup(day), fallback, strings.updateNotes())) {
            if (candidate != primary && candidate !in alternatives) alternatives += candidate
        }
        return Suggestion(primary, alternatives.take(2))
    }

    fun message(files: List<File>, strings: Strings = EnglishStrings()): String {
        val order = listOf(Change.ADDED, Change.MODIFIED, Change.RENAMED, Change.DELETED)
        val sorted = files.sortedWith(
            compareBy<File> { order.indexOf(it.change) }.thenByDescending { it.added + it.removed },
        )

        // Many files of one kind in one folder read better grouped.
        if (files.size > 3) {
            val kinds = files.map { it.change }.toSet()
            val folders = files.map { folder(it.path) }.toSet()
            if (kinds.size == 1) {
                val only = folders.singleOrNull()
                val place = if (only != null && only.isNotEmpty()) " " + strings.inFolder(only) else ""
                return verb(kinds.first(), true, strings) + " " + strings.notes(files.size) + place
            }
        }

        val clauses = mutableListOf<String>()
        for ((index, file) in sorted.withIndex()) {
            val clause = verb(verbKind(file), index == 0, strings) + " " + subject(file, strings)
            val candidate = (clauses + clause).joinToString(", ")
            if (index >= 2 && graphemeCount(candidate) > MAX_TEXT) break
            if (index >= 3) break
            clauses += clause
        }
        var text = clauses.joinToString(", ")
        val remaining = sorted.size - clauses.size
        if (remaining > 0) text += " " + strings.andMore(remaining)
        return text
    }

    private fun verbKind(file: File): Verb = when (file.change) {
        Change.ADDED -> Verb.ADD
        Change.DELETED -> Verb.REMOVE
        Change.RENAMED -> Verb.RENAME
        Change.MODIFIED -> if (file.added > 0 && file.removed > 0) Verb.REFINE else Verb.UPDATE
    }

    private fun verb(change: Change, capitalized: Boolean, strings: Strings) = verb(
        when (change) {
            Change.ADDED -> Verb.ADD
            Change.MODIFIED -> Verb.UPDATE
            Change.DELETED -> Verb.REMOVE
            Change.RENAMED -> Verb.RENAME
        },
        capitalized,
        strings,
    )

    private fun verb(kind: Verb, capitalized: Boolean, strings: Strings): String {
        val word = strings.verb(kind)
        return if (capitalized && word.isNotEmpty()) {
            val first = word.offsetByCodePoints(0, 1)
            word.substring(0, first).uppercase() + word.substring(first)
        } else word
    }

    /** "Nov 1 daily note" for date-named notes, otherwise the humanised stem. */
    fun subject(file: File, strings: Strings = EnglishStrings()): String {
        val name = lastComponent(file.path)
        // Only strip a real extension: "standup 2026.11.07" keeps its date.
        val ext = pathExtension(name)
        val stem = if (ext.any { it.isLetter() }) name.dropLast(ext.length + 1) else name
        dateInName(stem)?.let { date ->
            val dir = folder(file.path).lowercase()
            val kind = when {
                dir.contains("week") -> NoteKind.WEEKLY
                dir.contains("month") -> NoteKind.MONTHLY
                else -> NoteKind.DAILY
            }
            return strings.shortDate(date) + " " + strings.note(kind)
        }
        val words = stem.replace('-', ' ').replace('_', ' ').trim { it == ' ' || it == '\t' }
        val human = words.ifEmpty { name }
        // Keep acronyms and Title Case as written; lowercase plain capitalised words.
        return human.split(' ').filter { it.isNotEmpty() }.joinToString(" ") { w ->
            when {
                graphemeCount(w) > 1 && w == w.uppercase() -> w
                w.first().isUpperCase() && w.drop(1).all { it.isLowerCase() } -> w.lowercase()
                else -> w
            }
        }
    }

    /** Finds yyyy-MM-dd (or yyyy_MM_dd / yyyyMMdd) in a file stem. */
    fun dateInName(stem: String): LocalDate? {
        for (regex in DATE_PATTERNS) {
            val m = regex.find(stem) ?: continue
            val y = m.groupValues[1].toIntOrNull() ?: continue
            val mo = m.groupValues[2].toIntOrNull() ?: continue
            val d = m.groupValues[3].toIntOrNull() ?: continue
            if (mo !in 1..12 || d !in 1..31) continue
            // Calendar.date(from:) rolls an overflowing day (Apr 31) into the next month.
            return LocalDate.of(y, mo, 1).plusDays((d - 1).toLong())
        }
        return null
    }

    private val DATE_PATTERNS = listOf(
        Regex("""(\d{4})[-_.](\d{2})[-_.](\d{2})"""),
        Regex("""^(\d{4})(\d{2})(\d{2})$"""),
    )

    private fun lastComponent(path: String): String = path.trimEnd('/').substringAfterLast('/')

    private fun folder(path: String): String {
        val trimmed = path.trimEnd('/')
        val i = trimmed.lastIndexOf('/')
        return if (i < 0) "" else trimmed.substring(0, i)
    }

    private fun pathExtension(name: String): String {
        val i = name.lastIndexOf('.')
        return if (i > 0 && i < name.length - 1) name.substring(i + 1) else ""
    }

    /** Swift's `String.count`: extended grapheme clusters. */
    private fun graphemeCount(text: String): Int {
        val it = BreakIterator.getCharacterInstance(Locale.ROOT)
        it.setText(text)
        var n = 0
        while (it.next() != BreakIterator.DONE) n++
        return n
    }
}
