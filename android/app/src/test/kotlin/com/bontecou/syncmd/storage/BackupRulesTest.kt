package com.bontecou.syncmd.storage

import com.google.common.truth.Truth.assertThat
import com.google.common.truth.Truth.assertWithMessage
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Test
import org.w3c.dom.Element

/** Preferences that name vault paths or hold credentials must not come back on a reinstall or a new phone. */
class BackupRulesTest {
    private val private = listOf("sync_md_prefs", "repository_credentials", "device_ssh_keys", "github_session", "repository_locations",
        "background_sync", "background_sync_globals", "background_sync_guard", "background_runs", "vault_preferences", "auto_commit", "vault_widgets", "sync_all_approvals")

    private fun excluded(file: String, section: String): List<String> {
        val document = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File("src/main/res/xml/$file"))
        val nodes = (document.getElementsByTagName(section).item(0) as Element).getElementsByTagName("exclude")
        return (0 until nodes.length).map { nodes.item(it) as Element }
            .filter { it.getAttribute("domain") == "sharedpref" }.map { it.getAttribute("path").removeSuffix(".xml") }
    }

    @Test fun pathsAndCredentialsStayOutOfEveryBackup() {
        val sections = listOf(excluded("backup_rules.xml", "full-backup-content"),
            excluded("data_extraction_rules.xml", "cloud-backup"), excluded("data_extraction_rules.xml", "device-transfer"))
        sections.forEach { assertWithMessage("excluded preferences").that(it).containsAtLeastElementsIn(private) }
        assertThat(sections.toSet()).hasSize(1)
    }
}
