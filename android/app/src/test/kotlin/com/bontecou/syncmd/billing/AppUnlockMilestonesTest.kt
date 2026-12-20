package com.bontecou.syncmd.billing

import android.app.Activity
import com.bontecou.syncmd.milestones.Milestone
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** The unlock sheet's anonymous setup counts (paywall_tap, purchase_done, purchase_issue). */
@OptIn(ExperimentalCoroutinesApi::class)
class AppUnlockMilestonesTest {
    private class MemoryStore(override var reason: UnlockReason? = null, override var grandfatheringChecked: Boolean = false) : UnlockStore

    private class FakePlay(var owned: Set<String>? = emptySet(), var price: String? = "$9.99", var launches: Boolean = true) : BillingGateway {
        var deliver: (PurchaseUpdate) -> Unit = {}
        override suspend fun ownedProducts() = owned
        override suspend fun offer() = price?.let { UnlockOffer(it, null, null) }
        override fun launch(activity: Activity, offer: UnlockOffer): Boolean = launches
        override fun setListener(listener: (PurchaseUpdate) -> Unit) { deliver = listener }
    }

    private val activity: Activity = org.mockito.kotlin.mock()
    private val recorded = mutableListOf<String>()

    private fun TestScope.unlock(play: FakePlay) =
        AppUnlock(play, MemoryStore(), true, TestScope(UnconfinedTestDispatcher(testScheduler)), milestone = { m: Milestone -> recorded += m.key })

    @Test fun buyTapThenPurchase() = runTest {
        val play = FakePlay()
        val unlock = unlock(play)
        unlock.buy(activity)
        play.deliver(PurchaseUpdate.Owned(setOf("full_access")))
        assertEquals(listOf("paywall_tap|lifetime", "purchase_done|lifetime"), recorded)
    }

    @Test fun playOutcomesBecomeIssues() = runTest {
        val play = FakePlay()
        val unlock = unlock(play)
        unlock.buy(activity); play.deliver(PurchaseUpdate.Cancelled)
        unlock.buy(activity); play.deliver(PurchaseUpdate.Pending)
        play.deliver(PurchaseUpdate.Failed(6))
        assertEquals(listOf("paywall_tap|lifetime", "purchase_issue|cancelled", "paywall_tap|lifetime", "purchase_issue|pending", "purchase_issue|failed"), recorded)
    }

    @Test fun storeUnavailableAtBuyIsAFailure() = runTest {
        val unlock = unlock(FakePlay(price = null))
        unlock.buy(activity)
        assertEquals(listOf("paywall_tap|lifetime", "purchase_issue|failed"), recorded)
    }

    @Test fun restoreOutcomes() = runTest {
        unlock(FakePlay(owned = emptySet())).restore()
        assertEquals(listOf("purchase_issue|restore_not_found"), recorded)
        recorded.clear()
        unlock(FakePlay(owned = null)).restore()
        assertEquals("Play unreachable is not a restore result", emptyList<String>(), recorded)
        unlock(FakePlay(owned = setOf("full_access"))).restore()
        assertEquals(listOf("purchase_done|restored"), recorded)
    }
}
