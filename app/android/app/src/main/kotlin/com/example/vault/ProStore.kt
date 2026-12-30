package com.example.vault

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClient.BillingResponseCode
import com.android.billingclient.api.BillingClient.ProductType
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingFlowParams.ProductDetailsParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.ProductDetailsResponseListener
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.Purchase.PurchaseState
import com.android.billingclient.api.PurchasesResponseListener
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Buys Pro through Google Play, for
 * `lib/src/features/entitlements/pro_store.dart`.
 *
 * The billing library talks to the Play Store app on the phone; this app opens
 * no connection. Nothing is passed on but the product to buy, not even an
 * account id. The library's own usage reports are cut off in
 * `AndroidManifest.xml`.
 *
 * It connects when Dart first asks for something, not before.
 */
internal class ProStore(
    private val activity: Activity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "vaultberry/pro")
    private val main = Handler(Looper.getMainLooper())

    /** Whether the user has Pro, and when Play said so. Nothing of a vault. */
    private val preferences = activity.getSharedPreferences("pro", Context.MODE_PRIVATE)

    private var client: BillingClient? = null
    private val waiting = mutableListOf<(BillingClient?) -> Unit>()
    private var offers = emptyMap<String, Offer>()
    private var buying: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        client?.endConnection()
        client = null
        waiting.clear()
        buying = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "load" -> result.success(load())
            "save" -> {
                preferences.edit()
                    .putString(OWNED, call.argument<String>(OWNED))
                    .putLong(CONFIRMED_AT, call.argument<Number>(CONFIRMED_AT)?.toLong() ?: 0)
                    .putBoolean(ASK_AGAIN, call.argument<Boolean>(ASK_AGAIN) ?: true)
                    // At once: before a purchase, the app may be gone next.
                    .commit()
                result.success(null)
            }
            "owned" -> connected { it?.let { owned(it, result) } ?: unavailable(result) }
            "offers" -> {
                val plans = call.arguments<List<String>>().orEmpty()
                connected { it?.let { offers(it, plans, result) } ?: unavailable(result) }
            }
            "buy" -> buy(call.arguments as String, result)
            "manage" -> result.success(manage())
            else -> result.notImplemented()
        }
    }

    private fun load(): Map<String, Any?>? = if (preferences.contains(OWNED)) {
        mapOf(
            OWNED to preferences.getString(OWNED, null),
            CONFIRMED_AT to preferences.getLong(CONFIRMED_AT, 0),
            ASK_AGAIN to preferences.getBoolean(ASK_AGAIN, true),
        )
    } else {
        null
    }

    private fun unavailable(result: MethodChannel.Result) = result.error("unavailable", null, null)

    /** Runs [action] once Play is connected, or with null if it can't be. */
    private fun connected(action: (BillingClient?) -> Unit) {
        val client = client ?: newClient().also { client = it }
        if (client.isReady) return action(client)
        waiting += action
        if (waiting.size > 1) return
        client.startConnection(
            object : BillingClientStateListener {
                override fun onBillingSetupFinished(result: BillingResult) {
                    main.post { connectionEnded(client.takeIf { result.isOk }) }
                }

                override fun onBillingServiceDisconnected() {
                    main.post { connectionEnded(null) }
                }
            },
        )
    }

    private fun connectionEnded(client: BillingClient?) {
        val actions = waiting.toList()
        waiting.clear()
        for (action in actions) action(client)
    }

    private fun newClient() = BillingClient.newBuilder(activity.applicationContext)
        .setListener { result, purchases -> main.post { purchased(result, purchases.orEmpty()) } }
        .enablePendingPurchases(
            PendingPurchasesParams.newBuilder().enableOneTimeProducts().build(),
        )
        .enableAutoServiceReconnection()
        .build()

    private fun owned(client: BillingClient, result: MethodChannel.Result) =
        purchases(client, ProductType.INAPP) { once ->
            if (once == null) return@purchases unavailable(result)
            purchases(client, ProductType.SUBS) { subscriptions ->
                if (subscriptions == null) return@purchases unavailable(result)
                val pro = ProPurchases(once + subscriptions)
                acknowledge(client, pro.toAcknowledge) { worked ->
                    result.success(
                        mapOf(
                            "owned" to pro.owned,
                            "pending" to pro.isPending,
                            "settled" to (worked && !pro.isPending),
                        ),
                    )
                }
            }
        }

    /** The user's purchases as Play knows them, or null if it can't say. */
    private fun purchases(
        client: BillingClient,
        type: String,
        then: (List<Purchase>?) -> Unit,
    ) = client.queryPurchasesAsync(
        QueryPurchasesParams.newBuilder().setProductType(type).build(),
        firstOnMain(then).let { answer ->
            PurchasesResponseListener { result, purchases ->
                answer(purchases.takeIf { result.isOk })
            }
        },
    )

    /** Google refunds what isn't acknowledged within three days. */
    private fun acknowledge(
        client: BillingClient,
        purchases: List<Purchase>,
        then: (Boolean) -> Unit,
    ) {
        var left = purchases.size
        var worked = true
        if (left == 0) return then(true)
        for (purchase in purchases) {
            val answer = firstOnMain<Boolean> { isOk ->
                worked = worked && isOk
                if (--left == 0) then(worked)
            }
            client.acknowledgePurchase(
                AcknowledgePurchaseParams.newBuilder()
                    .setPurchaseToken(purchase.purchaseToken)
                    .build(),
            ) { result -> answer(result.isOk) }
        }
    }

    private fun <T> firstOnMain(then: (T) -> Unit) = firstAnswer({ main.post(it) }, then)

    /** Only what is in [plans] can be bought after this. */
    private fun offers(client: BillingClient, plans: List<String>, result: MethodChannel.Result) =
        subscription(client, plans) { subscription ->
            if (subscription == null) return@subscription unavailable(result)
            products(client, ProductType.INAPP, LIFETIME) { lifetime ->
                if (lifetime == null) return@products unavailable(result)
                offers = (subscription + lifetime).flatMap(::offersOf).toMap()
                    .filterKeys { it in plans }
                result.success(
                    // In this order on the paywall.
                    listOf(MONTHLY, YEARLY, LIFETIME_PLAN).mapNotNull { plan ->
                        offers[plan]?.let {
                            mapOf("plan" to plan, "price" to it.price, "trial" to it.trial)
                        }
                    },
                )
            }
        }

    /** Not asked for if none of [plans] needs it, so it doesn't have to exist. */
    private fun subscription(
        client: BillingClient,
        plans: List<String>,
        then: (List<ProductDetails>?) -> Unit,
    ) = if (MONTHLY in plans || YEARLY in plans) {
        products(client, ProductType.SUBS, SUBSCRIPTION, then)
    } else {
        then(emptyList())
    }

    private fun products(
        client: BillingClient,
        type: String,
        id: String,
        then: (List<ProductDetails>?) -> Unit,
    ) = client.queryProductDetailsAsync(
        QueryProductDetailsParams.newBuilder()
            .setProductList(
                listOf(
                    QueryProductDetailsParams.Product.newBuilder()
                        .setProductId(id)
                        .setProductType(type)
                        .build(),
                ),
            )
            .build(),
        firstOnMain(then).let { answer ->
            ProductDetailsResponseListener { result, found ->
                answer(found.productDetailsList.takeIf { result.isOk })
            }
        },
    )

    private fun offersOf(product: ProductDetails): List<Pair<String, Offer>> {
        product.oneTimePurchaseOfferDetails?.let {
            return listOf(LIFETIME_PLAN to Offer(product, it.offerToken, it.formattedPrice, null))
        }
        return product.subscriptionOfferDetails.orEmpty()
            .groupBy { it.basePlanId }
            .mapNotNull { (plan, offers) ->
                // Play leaves out a trial that this user had before.
                val trial = offers.find { it.freePhase != null }
                val offer = trial ?: offers.find { it.offerId == null } ?: return@mapNotNull null
                val price = offer.pricingPhases.pricingPhaseList.last().formattedPrice
                plan to Offer(product, offer.offerToken, price, trial?.freePhase?.billingPeriod)
            }
    }

    private val ProductDetails.SubscriptionOfferDetails.freePhase
        get() = pricingPhases.pricingPhaseList.firstOrNull()?.takeIf { it.priceAmountMicros == 0L }

    private fun buy(plan: String, result: MethodChannel.Result) {
        val offer = offers[plan]
        if (offer == null || buying != null) return result.success(FAILED)
        connected { client ->
            if (client == null) return@connected result.success(FAILED)
            val product = ProductDetailsParams.newBuilder()
                .setProductDetails(offer.product)
                .apply { offer.token?.let(::setOfferToken) }
                .build()
            buying = result
            val opened = client.launchBillingFlow(
                activity,
                BillingFlowParams.newBuilder().setProductDetailsParamsList(listOf(product)).build(),
            )
            if (!opened.isOk) purchased(opened, emptyList())
        }
    }

    /** The end of [buy], or a purchase that changed without it. */
    private fun purchased(result: BillingResult, purchases: List<Purchase>) {
        val waiting = buying ?: return channel.invokeMethod("changed", null)
        buying = null
        waiting.success(
            when (result.responseCode) {
                BillingResponseCode.OK ->
                    if (purchases.any { it.purchaseState == PurchaseState.PURCHASED }) {
                        BOUGHT
                    } else {
                        "pending"
                    }
                BillingResponseCode.ITEM_ALREADY_OWNED -> BOUGHT
                BillingResponseCode.USER_CANCELED -> "cancelled"
                else -> FAILED
            },
        )
    }

    private fun manage(): Boolean = try {
        val page = Uri.parse("https://play.google.com/store/account/subscriptions").buildUpon()
            .appendQueryParameter("sku", SUBSCRIPTION)
            .appendQueryParameter("package", activity.packageName)
            .build()
        activity.startActivity(Intent(Intent.ACTION_VIEW, page))
        true
    } catch (_: ActivityNotFoundException) {
        false
    }

    private val BillingResult.isOk get() = responseCode == BillingResponseCode.OK

    /** What [buy] needs. [trial] is an ISO 8601 period. */
    private class Offer(
        val product: ProductDetails,
        val token: String?,
        val price: String,
        val trial: String?,
    )

    companion object {
        // The products, as they have to be set up in the Play Console. The
        // subscription is only needed once `proPlansProvider` in Dart sells
        // it. It has the base plans "monthly" and "yearly", and a free trial
        // is an offer on a base plan.
        const val SUBSCRIPTION = "pro"
        const val LIFETIME = "pro_lifetime"
        private const val MONTHLY = "monthly"
        private const val YEARLY = "yearly"

        /** The names of `ProPlan` and `BuyResult` in Dart. */
        private const val LIFETIME_PLAN = "lifetime"
        private const val BOUGHT = "bought"
        private const val FAILED = "failed"

        private const val OWNED = "owned"
        private const val CONFIRMED_AT = "confirmedAt"
        private const val ASK_AGAIN = "askAgain"
    }
}

/**
 * Passes only the first answer on to [then], through [post]. The billing
 * library can answer a slow request twice: when it gives up on it, and when
 * the request ends after all. Flutter crashes the app if it gets two replies.
 *
 * Answers can come on any thread, so they are told apart where [post] runs.
 */
internal fun <T> firstAnswer(post: (() -> Unit) -> Unit, then: (T) -> Unit): (T) -> Unit {
    var isAnswered = false
    return { answer ->
        post {
            if (!isAnswered) {
                isAnswered = true
                then(answer)
            }
        }
    }
}

/** What a user's purchases add up to. */
internal class ProPurchases(all: List<Purchase>) {
    private val pro = all.filter { purchase ->
        purchase.products.any { it == ProStore.SUBSCRIPTION || it == ProStore.LIFETIME }
    }
    private val paid = pro.filter { it.purchaseState == PurchaseState.PURCHASED }

    /** The name of an `Owned` in Dart. */
    val owned = when {
        paid.any { ProStore.LIFETIME in it.products } -> "lifetime"
        paid.isNotEmpty() -> "subscription"
        else -> "nothing"
    }

    /** Whether a payment, such as cash in a shop, is still to come. */
    val isPending = pro.any { it.purchaseState == PurchaseState.PENDING }

    val toAcknowledge = paid.filterNot { it.isAcknowledged }
}
