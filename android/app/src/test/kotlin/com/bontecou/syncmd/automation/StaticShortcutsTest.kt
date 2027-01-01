package com.bontecou.syncmd.automation

import com.google.common.truth.Truth.assertWithMessage
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Test
import org.w3c.dom.Element

/** The release and debug launcher menus both offer Sync all, through the private trampoline of their own app. */
class StaticShortcutsTest {
    private fun elements(file: String, tag: String): List<Element> {
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(File(file)).getElementsByTagName(tag)
        return (0 until nodes.length).map { nodes.item(it) as Element }
    }

    @Test fun syncAllIsDeclaredEnabledAndOpensTheTrampoline() {
        for ((variant, app) in listOf("main" to "com.bontecou.syncmd", "debug" to "com.bontecou.syncmd.debug")) {
            val shortcut = elements("src/$variant/res/xml/shortcuts.xml", "shortcut").single { it.getAttribute("android:shortcutId") == "sync-all" }
            val intent = shortcut.getElementsByTagName("intent").item(0) as Element
            val extra = intent.getElementsByTagName("extra").item(0) as Element
            assertWithMessage(variant).that(listOf(shortcut.getAttribute("android:enabled"), shortcut.getAttribute("android:shortcutShortLabel"),
                intent.getAttribute("android:targetPackage"), intent.getAttribute("android:targetClass"),
                extra.getAttribute("android:name"), extra.getAttribute("android:value")))
                .containsExactly("true", "@string/sync_all_title", app, VaultShortcutActivity::class.java.name,
                    VaultShortcutActivity.ACTION, VaultShortcutActivity.SYNC_ALL).inOrder()
        }
    }

    @Test fun onlyTheAppItselfCanStartTheTrampoline() {
        val activity = elements("src/main/AndroidManifest.xml", "activity").single { it.getAttribute("android:name") == VaultShortcutActivity::class.java.name }
        assertWithMessage("exported").that(activity.getAttribute("android:exported")).isEqualTo("false")
    }
}
