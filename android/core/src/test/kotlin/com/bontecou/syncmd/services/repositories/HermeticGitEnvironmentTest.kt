package com.bontecou.syncmd.services.repositories

import org.junit.Assert.assertNull
import org.junit.Test

/** build.gradle.kts strips these so JGit can't let them override the identities tests configure. */
class HermeticGitEnvironmentTest {
    @Test fun `git identity environment variables are not visible to tests`() {
        listOf(
            "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
            "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        ).forEach { assertNull(it, System.getenv(it)) }
    }
}
