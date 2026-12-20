package com.bontecou.syncmd.milestones

import com.google.gson.JsonParser
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The recorder's consent, once-per-install, queue and delivery rules (docs/analytics/app-milestones.md). */
@OptIn(ExperimentalCoroutinesApi::class)
class AppMilestonesTest {
    private class MemoryStore(var state: MilestoneState = MilestoneState()) : MilestoneStore {
        override fun load() = state
        override fun save(state: MilestoneState) { this.state = state }
    }

    private class FakeSender(var status: Int = 204) : MilestoneSender {
        val bodies = mutableListOf<String>()
        override suspend fun post(body: String): Int { bodies += body; return status }
    }

    private class Harness(
        val scope: TestScope,
        val store: MemoryStore = MemoryStore(),
        val sender: FakeSender = FakeSender(),
        var rule: RegionRule? = RegionRule.OPT_OUT,
        version: String = "1.1.5",
        logOnly: Boolean = false,
    ) {
        val logs = mutableListOf<String>()
        var regionCalls = 0
        val dispatcher = StandardTestDispatcher(scope.testScheduler)
        val recorder = AppMilestones(store, { regionCalls++; rule }, sender, version, logOnly, { logs += it },
            parentScope = scope, serial = dispatcher, io = dispatcher)

        fun events(body: String) = JsonParser.parseString(body).asJsonObject.getAsJsonArray("events")
            .map { it.asJsonObject.let { e -> e.get("name").asString + "|" + e.get("label").asString } }
    }

    private fun m(name: MilestoneName, label: String) = Milestone(name, label)
    private val welcome = m(MilestoneName.ONBOARDING_STEP, "welcome")
    private val otherWays = m(MilestoneName.ONBOARDING_STEP, "other_ways")

    /** Every pair the contract allows (fewer than 50). */
    private val allPairs = MilestoneName.entries.flatMap { name -> name.labels.map { Milestone(name, it) } }

    @Test fun optOutRegionSendsByDefaultWithDefaultConsent() = runTest {
        val h = Harness(this)
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals(1, h.sender.bodies.size)
        val body = JsonParser.parseString(h.sender.bodies.single()).asJsonObject
        assertEquals("default", body.get("consent").asString)
        assertEquals(listOf("onboarding_step|welcome"), h.events(h.sender.bodies.single()))
        assertTrue("Delivered pairs leave the queue", h.store.state.queue.isEmpty())
        assertEquals(RegionRule.OPT_OUT, h.store.state.rule)
    }

    @Test fun optInRegionRecordsNothingUntilAllow() = runTest {
        val h = Harness(this, rule = RegionRule.OPT_IN)
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertTrue(h.sender.bodies.isEmpty())
        assertTrue("Nothing is kept before a decision", h.store.state.recorded.isEmpty())
        assertEquals(WelcomeConsent.PROMPT, h.recorder.consent.value?.welcome)

        h.recorder.allow()
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals("explicit", JsonParser.parseString(h.sender.bodies.single()).asJsonObject.get("consent").asString)
        assertEquals(WelcomeConsent.NOTICE, h.recorder.consent.value?.welcome)
    }

    @Test fun failedRegionLookupCountsAsOptInAndIsRetriedNextLaunch() = runTest {
        val h = Harness(this, rule = null)
        h.recorder.start(null)
        h.recorder.record(welcome)
        advanceUntilIdle()
        assertEquals(RegionRule.OPT_IN, h.recorder.consent.value?.effectiveRule)
        assertTrue(h.store.state.recorded.isEmpty())
        assertNull("No answer is not cached", h.store.state.rule)

        val next = Harness(this, store = h.store, rule = RegionRule.OPT_OUT)
        next.recorder.start(null)
        advanceUntilIdle()
        assertEquals(1, next.regionCalls)
        assertEquals(RegionRule.OPT_OUT, h.store.state.rule)
    }

    @Test fun cachedRegionIsNotAskedAgain() = runTest {
        val h = Harness(this, store = MemoryStore(MilestoneState(rule = RegionRule.OPT_OUT)))
        h.recorder.start(null)
        advanceUntilIdle()
        assertEquals(0, h.regionCalls)
    }

    @Test fun milestonesBeforeTheRegionAnswerWaitInMemory() = runTest {
        val h = Harness(this)
        h.recorder.record(welcome) // before start(): the region is not known yet
        advanceUntilIdle()
        assertTrue(h.store.state.recorded.isEmpty())
        h.recorder.start(null)
        advanceUntilIdle()
        assertEquals(listOf("onboarding_step|welcome"), h.events(h.sender.bodies.single()))

        val optIn = Harness(this, rule = RegionRule.OPT_IN)
        optIn.recorder.record(welcome)
        optIn.recorder.start(null)
        advanceUntilIdle()
        assertTrue("Dropped when the answer is opt-in", optIn.store.state.recorded.isEmpty())
    }

    @Test fun eachPairIsRecordedOncePerInstall() = runTest {
        val h = Harness(this)
        h.recorder.start(null)
        repeat(3) { h.recorder.record(welcome) }
        h.recorder.flush()
        advanceUntilIdle()
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals(1, h.sender.bodies.size)
        assertEquals(listOf("onboarding_step|welcome"), h.events(h.sender.bodies.single()))

        // A new launch with the same stored set still skips it.
        val again = Harness(this, store = h.store)
        again.recorder.start(null)
        again.recorder.record(welcome)
        again.recorder.flush()
        advanceUntilIdle()
        assertTrue(again.sender.bodies.isEmpty())
    }

    @Test fun queueIsCappedAndDropsNewOnesUnrecorded() {
        assertEquals(50, MilestoneLedger.MAX_QUEUE)
        assertEquals(20, MilestoneLedger.MAX_BATCH)
        // The contract has fewer than 50 pairs, so the cap is exercised with a smaller one.
        val ledger = MilestoneLedger(maxQueue = 5)
        allPairs.take(6).forEach { ledger.record(it, sharing = true) }
        assertEquals(allPairs.take(5), ledger.queue)
        assertFalse("A dropped pair is not marked recorded, so it can count later", allPairs[5].key in ledger.recorded)
        ledger.applyResult(ledger.nextBatch(), 204)
        assertTrue(ledger.record(allPairs[5], sharing = true))
        assertEquals("Stored queues are trimmed to the cap", 5, MilestoneLedger(queue = allPairs, maxQueue = 5).queue.size)
        assertFalse("Nothing is recorded while sharing is off", MilestoneLedger().record(welcome, sharing = false))
    }

    @Test fun sendsInBatchesOfTwenty() = runTest {
        val h = Harness(this)
        h.recorder.start(null)
        allPairs.forEach { h.recorder.record(it) }
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals(listOf(20, allPairs.size - 20), h.sender.bodies.map { h.events(it).size })
        assertTrue(h.store.state.queue.isEmpty())
    }

    @Test fun responsesDecideWhatStaysQueued() = runTest {
        for ((status, kept) in listOf(204 to false, 400 to false, 500 to true, 429 to true, MilestoneSender.NETWORK_FAILURE to true)) {
            val h = Harness(this, sender = FakeSender(status))
            h.recorder.start(null)
            h.recorder.record(welcome)
            h.recorder.flush()
            advanceUntilIdle()
            assertEquals("status $status", kept, h.store.state.queue.isNotEmpty())
            assertEquals("Recorded once regardless", setOf("onboarding_step|welcome"), h.store.state.recorded)
        }
    }

    @Test fun keptBatchIsRetriedOnTheNextTrigger() = runTest {
        val h = Harness(this, sender = FakeSender(503))
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        h.sender.status = 204
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals(listOf(listOf("onboarding_step|welcome"), listOf("onboarding_step|welcome")), h.sender.bodies.map(h::events))
        assertTrue(h.store.state.queue.isEmpty())
    }

    @Test fun turningSharingOffDeletesTheQueueAndStopsSending() = runTest {
        val h = Harness(this, sender = FakeSender(503))
        h.recorder.start(null)
        h.recorder.record(welcome)
        advanceUntilIdle()
        assertEquals(1, h.store.state.queue.size)
        h.recorder.setSharing(false)
        h.recorder.record(otherWays)
        h.recorder.flush()
        advanceUntilIdle()
        assertTrue(h.store.state.queue.isEmpty())
        assertEquals(SharingChoice.DECLINED, h.store.state.choice)
        assertFalse(h.recorder.consent.value!!.sharing)
        assertTrue("The deleted queue is never posted", h.sender.bodies.isEmpty())
    }

    @Test fun suffixedVersionIsNeverSent() = runTest {
        for (version in listOf("1.1.5-debug", "1.1.5-e2e", "1.1.5.1", "v1.1", "1234.1")) {
            val h = Harness(this, version = version)
            h.recorder.start(null)
            h.recorder.record(welcome)
            h.recorder.flush()
            advanceUntilIdle()
            assertTrue(version, h.sender.bodies.isEmpty())
        }
        val h = Harness(this, version = "1.2")
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertEquals("1.2", JsonParser.parseString(h.sender.bodies.single()).asJsonObject.get("version").asString)
    }

    @Test fun logOnlyNeverCallsTheSender() = runTest {
        val h = Harness(this, version = "1.1.5-debug", logOnly = true)
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.flush()
        advanceUntilIdle()
        assertTrue(h.sender.bodies.isEmpty())
        assertEquals(1, h.logs.size)
        assertEquals(listOf("onboarding_step|welcome"), h.events(h.logs.single()))
        assertTrue("A logged batch counts as handled", h.store.state.queue.isEmpty())
    }

    @Test fun qaOverrideForcesTheRegionAndResets() = runTest {
        val h = Harness(this, rule = RegionRule.OPT_OUT)
        h.recorder.start(null)
        h.recorder.record(welcome)
        h.recorder.allow()
        advanceUntilIdle()
        h.recorder.qaOverride(RegionRule.OPT_IN, reset = true)
        advanceUntilIdle()
        assertEquals(WelcomeConsent.PROMPT, h.recorder.consent.value?.welcome)
        assertTrue(h.store.state.recorded.isEmpty())
        assertEquals(SharingChoice.UNSET, h.store.state.choice)
        assertEquals("The override is not persisted", RegionRule.OPT_OUT, h.store.state.rule)
    }

    @Test fun pairsOutsideTheContractCannotBeBuilt() {
        val rejected = runCatching { Milestone(MilestoneName.FIRST_SYNC, "fetch") }
        assertTrue(rejected.isFailure)
        assertNull("Stored keys outside the contract are dropped", Milestone.fromKey("first_sync|fetch"))
        assertNull(Milestone.fromKey("unknown|x"))
        assertEquals(welcome, Milestone.fromKey("onboarding_step|welcome"))
    }
}
