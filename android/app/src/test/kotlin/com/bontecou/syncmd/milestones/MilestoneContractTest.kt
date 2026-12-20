package com.bontecou.syncmd.milestones

import com.bontecou.syncmd.billing.PurchaseUpdate
import com.bontecou.syncmd.onboarding.GuideTarget
import com.bontecou.syncmd.sync.VaultSyncKind
import com.google.gson.JsonParser
import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Consent table, wire format, label mappings and the contract doc's allowlist. */
class MilestoneContractTest {
    @Test fun consentTableRegionByChoice() {
        data class Row(val rule: RegionRule?, val choice: SharingChoice, val basis: ConsentBasis?, val welcome: WelcomeConsent)
        val table = listOf(
            Row(RegionRule.OPT_OUT, SharingChoice.UNSET, ConsentBasis.DEFAULT, WelcomeConsent.NOTICE),
            Row(RegionRule.OPT_OUT, SharingChoice.ALLOWED, ConsentBasis.EXPLICIT, WelcomeConsent.NOTICE),
            Row(RegionRule.OPT_OUT, SharingChoice.DECLINED, null, WelcomeConsent.NONE),
            Row(RegionRule.OPT_IN, SharingChoice.UNSET, null, WelcomeConsent.PROMPT),
            Row(RegionRule.OPT_IN, SharingChoice.ALLOWED, ConsentBasis.EXPLICIT, WelcomeConsent.NOTICE),
            Row(RegionRule.OPT_IN, SharingChoice.DECLINED, null, WelcomeConsent.NONE),
            // No answer from /_i/region counts as opt-in.
            Row(null, SharingChoice.UNSET, null, WelcomeConsent.PROMPT),
            Row(null, SharingChoice.ALLOWED, ConsentBasis.EXPLICIT, WelcomeConsent.NOTICE),
            Row(null, SharingChoice.DECLINED, null, WelcomeConsent.NONE),
        )
        for (row in table) {
            val consent = MilestoneConsent(row.rule, row.choice)
            assertEquals(row.toString(), row.basis, consent.basis)
            assertEquals(row.toString(), row.basis != null, consent.sharing)
            assertEquals(row.toString(), row.welcome, consent.welcome)
        }
    }

    @Test fun regionResponseParsing() {
        assertEquals(RegionRule.OPT_IN, RegionRule.parseResponse("""{"rule":"opt-in"}"""))
        assertEquals(RegionRule.OPT_OUT, RegionRule.parseResponse("""{"rule":"opt-out","country":"US"}"""))
        assertNull(RegionRule.parseResponse("""{"rule":"maybe"}"""))
        assertNull(RegionRule.parseResponse("<html>Not found</html>"))
        assertNull(RegionRule.parseResponse(""))
    }

    @Test fun payloadHasExactlyTheContractKeys() {
        val body = MilestonePayload.json(ConsentBasis.DEFAULT, "1.1.5",
            listOf(Milestone(MilestoneName.ONBOARDING_STEP, "welcome"), Milestone(MilestoneName.FIRST_SYNC, "pull")))
        val json = JsonParser.parseString(body).asJsonObject
        assertEquals(listOf("consent", "platform", "version", "events"), json.keySet().toList())
        assertEquals("default", json.get("consent").asString)
        assertEquals("android", json.get("platform").asString)
        assertEquals("1.1.5", json.get("version").asString)
        val events = json.getAsJsonArray("events").map { it.asJsonObject }
        events.forEach { assertEquals(setOf("name", "label"), it.keySet()) }
        assertEquals(listOf("onboarding_step" to "welcome", "first_sync" to "pull"), events.map { it.get("name").asString to it.get("label").asString })
        assertEquals("explicit", JsonParser.parseString(MilestonePayload.json(ConsentBasis.EXPLICIT, "1.2",
            listOf(Milestone(MilestoneName.PAYWALL_TAP, "lifetime")))).asJsonObject.get("consent").asString)
    }

    @Test fun batchSizeIsOneToTwenty() {
        assertTrue(runCatching { MilestonePayload.json(ConsentBasis.DEFAULT, "1.0", emptyList()) }.isFailure)
        val all = MilestoneName.entries.flatMap { n -> n.labels.map { Milestone(n, it) } }
        assertTrue(runCatching { MilestonePayload.json(ConsentBasis.DEFAULT, "1.0", all.take(21)) }.isFailure)
        val twenty = MilestonePayload.json(ConsentBasis.DEFAULT, "999.999.999", all.take(20))
        assertTrue("Body stays under 4000 bytes", twenty.toByteArray().size <= MilestonePayload.MAX_BYTES)
    }

    @Test fun versionFilter() {
        listOf("1.1", "1.1.5", "0.0.1", "999.999.999").forEach { assertEquals(it, MilestonePayload.sanitizedVersion(it)) }
        listOf("1.1.5-debug", "1.1.5-e2e", "1", "1.1.5.1", "1234.0", "v1.2", " 1.2", "1.2 ", "", null)
            .forEach { assertNull(it.toString(), MilestonePayload.sanitizedVersion(it)) }
    }

    @Test fun namesAndLabelsMatchTheServerPatterns() {
        val name = Regex("^[a-z][a-z0-9_]{0,39}$")
        val label = Regex("^[a-z0-9_]{0,40}$")
        MilestoneName.entries.forEach { n ->
            assertTrue(n.wire, name.matches(n.wire))
            n.labels.forEach { assertTrue("${n.wire}|$it", label.matches(it)) }
        }
    }

    /** The doc's table is what the server allowlist copies; the app must hold exactly the same pairs. */
    @Test fun allowlistMatchesTheContractDoc() {
        val doc = generateSequence(File("").absoluteFile) { it.parentFile }
            .map { File(it, "docs/analytics/app-milestones.md") }.first { it.isFile }
        // Only the "## Milestones" table; other sections (e.g. "## Android") have their own tables.
        val rows = doc.readLines().dropWhile { it != "## Milestones" }.drop(1).takeWhile { !it.startsWith("## ") }
            .filter { it.startsWith("| `") }.associate { line ->
            val cells = line.split('|').map(String::trim)
            val names = Regex("`([^`]*)`").findAll(cells[1]).map { it.groupValues[1] }.toList()
            names.single() to Regex("`([^`]*)`").findAll(cells[2]).map { it.groupValues[1] }.toSet()
        }
        assertEquals(rows.keys, MilestoneName.entries.map { it.wire }.toSet())
        MilestoneName.entries.forEach { assertEquals(it.wire, rows[it.wire], it.labels) }
        ANDROID_SENDS.forEach { (name, labels) -> assertTrue(name.wire, name.labels.containsAll(labels)) }
    }

    @Test fun labelMappings() {
        assertEquals(listOf("onboarding_step|other_ways", "onboarding_done|no_github"), MilestoneLabels.onboardingChoice(GuideTarget.URL).map { it.key })
        assertEquals(listOf("onboarding_done|demo"), MilestoneLabels.onboardingChoice(GuideTarget.SAMPLE).map { it.key })
        assertTrue("GitHub waits for its sign-in result", MilestoneLabels.onboardingChoice(GuideTarget.LOGIN).isEmpty())
        assertTrue(MilestoneLabels.onboardingChoice(GuideTarget.HOME).isEmpty())
        assertTrue(MilestoneLabels.onboardingChoice(GuideTarget.STORAGE).isEmpty())

        assertEquals(listOf("github_sign_in|succeeded", "onboarding_done|github"), MilestoneLabels.signedIn(withToken = false).map { it.key })
        assertEquals(listOf("token_sign_in|succeeded", "onboarding_done|token"), MilestoneLabels.signedIn(withToken = true).map { it.key })
        assertEquals("github_sign_in|failed", MilestoneLabels.signInFailed(withToken = false).key)
        assertEquals("token_sign_in|failed", MilestoneLabels.signInFailed(withToken = true).key)
        assertEquals("github_sign_in|cancelled", MilestoneLabels.GITHUB_CANCELLED.key)
        assertEquals("onboarding_step|token", MilestoneLabels.TOKEN_STEP.key)
        assertEquals("onboarding_step|save_location", MilestoneLabels.SAVE_LOCATION_STEP.key)

        assertEquals(listOf("first_sync|pull"), MilestoneLabels.sync(VaultSyncKind.PULL).map { it.key })
        for (kind in listOf(VaultSyncKind.PUSH, VaultSyncKind.COMMIT_PUSH, VaultSyncKind.PUSH_BRANCH))
            assertEquals(kind.name, listOf("first_sync|push"), MilestoneLabels.sync(kind).map { it.key })
        assertEquals(listOf("first_sync|pull", "first_sync|push"), MilestoneLabels.sync(VaultSyncKind.PULL_THEN_PUSH).map { it.key })
        assertEquals("first_repo|cloned", MilestoneLabels.FIRST_CLONE.key)
        assertEquals("first_repo|linked", MilestoneLabels.FIRST_LINK.key)

        assertEquals(mapOf(PaywallContext.VAULT_CHECK to "vault_check", PaywallContext.DISCOVER_REPOS to "discover_repos",
            PaywallContext.PUBLISH_FOLDER to "publish_folder", PaywallContext.OTHER to "other"),
            PaywallContext.entries.associateWith { MilestoneLabels.paywallView(it).label })
        assertEquals("paywall_price|loaded", MilestoneLabels.paywallPrice(true).key)
        assertEquals("paywall_price|unavailable", MilestoneLabels.paywallPrice(false).key)
        assertEquals("purchase_issue|cancelled", MilestoneLabels.purchaseIssue(PurchaseUpdate.Cancelled)?.key)
        assertEquals("purchase_issue|pending", MilestoneLabels.purchaseIssue(PurchaseUpdate.Pending)?.key)
        assertEquals("purchase_issue|failed", MilestoneLabels.purchaseIssue(PurchaseUpdate.Failed(6))?.key)
        assertNull(MilestoneLabels.purchaseIssue(PurchaseUpdate.Owned(setOf("full_access"))))
    }

    @Test fun everyAndroidPairIsWired() {
        // Each pair Android claims to send comes from one of the mappings above.
        val wired = buildSet {
            GuideTarget.entries.forEach { t -> MilestoneLabels.onboardingChoice(t).forEach { add(it.key) } }
            listOf(true, false).forEach { t -> MilestoneLabels.signedIn(t).forEach { add(it.key) }; add(MilestoneLabels.signInFailed(t).key); add(MilestoneLabels.paywallPrice(t).key) }
            VaultSyncKind.entries.forEach { k -> MilestoneLabels.sync(k).forEach { add(it.key) } }
            PaywallContext.entries.forEach { add(MilestoneLabels.paywallView(it).key) }
            listOf(PurchaseUpdate.Cancelled, PurchaseUpdate.Pending, PurchaseUpdate.Failed(1)).forEach { add(MilestoneLabels.purchaseIssue(it)!!.key) }
            with(MilestoneLabels) {
                listOf(WELCOME, TOKEN_STEP, SAVE_LOCATION_STEP, DEMO, GITHUB_CANCELLED, FIRST_CLONE, FIRST_LINK, BUY_TAP, PURCHASED, RESTORED,
                    PURCHASE_FAILED, RESTORE_NOT_FOUND).forEach { add(it.key) }
            }
        }
        val claimed = ANDROID_SENDS.flatMap { (n, labels) -> labels.map { "${n.wire}|$it" } }.toSet()
        assertEquals(claimed, wired)
    }

    @Test fun fileStoreRoundTripsAndToleratesDamage() {
        val dir = Files.createTempDirectory("milestones").toFile()
        try {
            val file = File(dir, FileMilestoneStore.FILE_NAME)
            val store = FileMilestoneStore(file)
            assertEquals(MilestoneState(), store.load())
            val state = MilestoneState(RegionRule.OPT_OUT, SharingChoice.ALLOWED, setOf("onboarding_step|welcome", "first_sync|pull"),
                listOf(Milestone(MilestoneName.FIRST_SYNC, "pull")))
            store.save(state)
            assertEquals(state, FileMilestoneStore(file).load())
            assertTrue("No temporary file is left", dir.listFiles()!!.map { it.name } == listOf(FileMilestoneStore.FILE_NAME))
            file.writeText("{not json")
            assertEquals(MilestoneState(), store.load())
        } finally { dir.deleteRecursively() }
    }
}
