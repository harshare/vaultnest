package com.example.vault

import com.android.billingclient.api.Purchase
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
}
