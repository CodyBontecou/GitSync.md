package com.bontecou.syncmd.services.git.lfs

import com.bontecou.syncmd.services.files.RepositoryFiles
import org.eclipse.jgit.api.Git
import org.eclipse.jgit.attributes.Attribute
import org.eclipse.jgit.attributes.AttributesNode
import org.eclipse.jgit.attributes.AttributesRule
import org.eclipse.jgit.lib.Repository
import java.io.File

/**
 * "Use Git LFS" from the commit sheet. Writes the same `.gitattributes` text as iOS
 * (`GitLFSService.addLFSAttributeRules`): `*.pdf`, `*.PDF` and the extension as typed for known
 * binary types, an exact path for other large binaries.
 */
internal object LfsAutoTracking {
    suspend fun track(git: Git, plan: LfsTrackingPlan) {
        val repo = git.repository
        LfsExtensionTracking.validate(git, plan)
        val paths = plan.candidates.map { it.path }
        require(paths.isNotEmpty()) { "Select files from the current tracking review" }
        if (LfsTracking.undecided(repo, paths) != paths ||
            plan.candidates.any { LfsObjectStore.hash(LfsTracking.checkedFile(repo, it.path)) != it.identity }) throw LfsExtensionReviewChanged()
        val root = File(repo.workTree.canonicalFile, ".gitattributes")
        val original = if (root.exists()) RepositoryFiles().read(plan.path, ".gitattributes").content
            ?: error("The .gitattributes file cannot safely be edited as UTF-8 text") else ""
        val updated = withRules(repo, paths, original)
        LfsExtensionTracking.validate(git, plan)
        LfsTracking.writeAttributes(repo, plan.attributesRevision, updated)
    }

    private fun withRules(repo: Repository, paths: List<String>, original: String): String {
        var text = repairLegacyRules(original)
        var left = notLfs(repo, paths, text)
        while (left.isNotEmpty()) {
            val path = left.first()
            // The exact rule is for a file the extension rules can't reach, such as one below a later `!filter`.
            text = listOf(LfsTracking.extensionPatterns(path), listOf(LfsTracking.exactPattern(path))).filter { it.isNotEmpty() }
                .map { addRules(it, text) }.firstOrNull { notLfs(repo, listOf(path), it).isEmpty() }
                ?: error("Higher-priority tracking rules prevent this choice. Review nested or info attributes first.")
            // This file's extension rule may cover later ones too.
            left = notLfs(repo, left.drop(1), text)
        }
        return text
    }

    private fun notLfs(repo: Repository, paths: List<String>, text: String): List<String> {
        val rules = GitLfs.attributes(repo, paths, parse(text))
        return paths.filter { rules[it]?.getValue("filter") != "lfs" }
    }

    private fun parse(text: String) = AttributesNode().apply { text.byteInputStream().use { parse(it) } }

    private fun addRules(patterns: List<String>, text: String): String {
        val existing = parse(text).rules.filter { it.filter()?.value == "lfs" }.map { it.pattern }.toSet()
        val added = patterns.filter { pattern -> parse("$pattern filter").rules.single().pattern !in existing }
            .joinToString("") { "$it ${LfsExtensionTracking.lfs}\n" }
        // Git uses the last matching rule, so an extension rule after a file's `-filter` would undo
        // "Keep in regular Git". Rules above the first such choice, like `* text=auto`, still come first.
        val choice = if (patterns.all { it.startsWith("*.") }) firstNonLfsChoice(text) else null
        return when {
            added.isEmpty() -> text
            choice != null -> text.substring(0, choice) + added + text.substring(choice)
            else -> text + (if (text.isNotEmpty() && !text.endsWith('\n')) "\n" else "") + added
        }
    }

    /** Where the first rule that keeps files out of LFS starts. */
    private fun firstNonLfsChoice(text: String): Int? {
        var start = 0
        for (line in text.split('\n')) {
            val filter = parse(line.removePrefix("\uFEFF")).rules.firstOrNull()?.takeIf { !it.pattern.startsWith("[attr]") }?.filter()
            if (filter != null && filter.state != Attribute.State.UNSPECIFIED && filter.value != "lfs")
                return if (line.startsWith("\uFEFF")) start + 1 else start
            start += line.length + 1
        }
        return null
    }

    private fun AttributesRule.filter(): Attribute? = attributes.lastOrNull { it.key == "filter" }

    /**
     * iOS versions before issue #575 escaped spaces with a backslash (`/My\ File.epub filter=lfs …`),
     * which Git can't read. iOS rewrites those lines quoted whenever it adds a rule, so Android does too.
     * Only lines exactly as iOS wrote them qualify.
     */
    private fun repairLegacyRules(text: String): String = text.split('\n').joinToString("\n") { line ->
        val body = line.removeSuffix("\r")
        legacyPath(body)?.let { "${LfsTracking.exactPattern(it)} ${LfsExtensionTracking.lfs}" + line.substring(body.length) } ?: line
    }

    private fun legacyPath(line: String): String? {
        val suffix = " ${LfsExtensionTracking.lfs}"
        if (!line.startsWith('/') || !line.endsWith(suffix) || line.length <= suffix.length + 1) return null
        val pattern = line.substring(1, line.length - suffix.length)
        val escaped = " \t\"*?[]#"
        val path = StringBuilder()
        var hasBlank = false
        var position = 0
        while (position < pattern.length) {
            var char = pattern[position]
            if (char == '\\') {
                char = pattern.getOrNull(++position)?.takeIf { it in escaped } ?: return null
                hasBlank = hasBlank || char == ' ' || char == '\t'
            } else if (char in escaped) return null
            path.append(char)
            position++
        }
        return path.toString().takeIf { hasBlank }
    }
}
