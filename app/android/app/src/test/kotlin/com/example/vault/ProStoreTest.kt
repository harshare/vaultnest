package com.example.vault

import com.android.billingclient.api.Purchase
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProStoreTest {
    /** As Play describes it. 4 is a payment that hasn't arrived. */
    private fun purchase(product: String, state: Int = 0, acknowledged: Boolean = true) = Purchase(
        JSONObject()
            .put("productIds", JSONArray(listOf(product)))
            .put("purchaseToken", "token of $product")
            .put("purchaseState", state)
            .put("acknowledged", acknowledged)
            .toString(),
        "signature",
    )

    @Test
    fun `purchases add up to what is owned`() {
        val subscription = purchase(ProStore.SUBSCRIPTION)
        val lifetime = purchase(ProStore.LIFETIME)
        assertEquals("nothing", ProPurchases(emptyList()).owned)
        assertEquals("nothing", ProPurchases(listOf(purchase("something else"))).owned)
        assertEquals("subscription", ProPurchases(listOf(subscription)).owned)
        assertEquals("lifetime", ProPurchases(listOf(subscription, lifetime)).owned)
    }

    @Test
    fun `an unpaid purchase is pending, not owned or acknowledged`() {
        val pro = ProPurchases(listOf(purchase(ProStore.LIFETIME, state = 4, acknowledged = false)))
        assertEquals("nothing", pro.owned)
        assertTrue(pro.isPending)
        assertTrue(pro.toAcknowledge.isEmpty())
    }

    @Test
    fun `only new purchases of Pro are acknowledged`() {
        val new = purchase(ProStore.LIFETIME, acknowledged = false)
        val other = purchase("something else", acknowledged = false)
        val pro = ProPurchases(listOf(purchase(ProStore.SUBSCRIPTION), new, other))
        assertEquals(listOf(new), pro.toAcknowledge)
        assertFalse(pro.isPending)
    }

    @Test
    fun `a request that Play answers twice is answered once`() {
        val main = mutableListOf<() -> Unit>()
        val replies = mutableListOf<String?>()
        val answer = firstAnswer<String?>({ main += it }) { replies += it }
        // Given up on, then answered late, both before the main thread runs.
        answer(null)
        answer("late")
        main.forEach { it() }
        assertEquals(listOf(null), replies)
        answer("later")
        main.last()()
        assertEquals(listOf(null), replies)
    }

    /** Each has to go through [firstAnswer]. */
    @Test
    fun `no billing callback replies on its own`() {
        val source = File("src/main/kotlin/com/example/vault/ProStore.kt").readText()
        // Connecting and buying forget who waits before they reply.
        assertEquals(4, Regex("""main\.post""").findAll(source).count())
        assertEquals(3, Regex("""firstOnMain(<Boolean>)?[ (]""").findAll(source).count() - 1)
    }
}
