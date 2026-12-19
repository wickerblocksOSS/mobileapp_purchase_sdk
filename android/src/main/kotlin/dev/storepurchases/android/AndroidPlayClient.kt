package dev.storepurchases.android

import android.content.Context
import android.app.Activity
import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.ConsumeParams
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.QueryPurchasesParams
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.ProductDetails
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.QueryProductDetailsParams

internal class AndroidPlayClock : PlayClock {
    private val handler = Handler(Looper.getMainLooper())
    override fun now() = SystemClock.elapsedRealtime()
    override fun later(ms: Long, action: () -> Unit) { check(handler.postDelayed({ action() }, ms)) }
    fun dispatch(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) action() else handler.post { action() }
    }
}

/** One native BillingClient; checkout is internal and journal-gated. */
internal class AndroidPlayClient(context: Context, private val clock: AndroidPlayClock) : PlayClient, PlayPurchaseClient, PlayAcknowledgementClient, PlayConsumptionClient, PlaySubscriptionClient {
    private var observer: ((PlayReceiptBatch)->Unit)? = null
    private val billing = BillingClient.newBuilder(context.applicationContext)
        .setListener { result, purchases -> clock.dispatch { observer?.invoke(batch(result, purchases)) } }
        .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().enablePrepaidPlans().build())
        .build()
    override val ready get() = billing.isReady
    override fun connect(setup: (Int) -> Unit, disconnected: () -> Unit) {
        billing.startConnection(object : BillingClientStateListener {
            override fun onBillingSetupFinished(result: BillingResult) = clock.dispatch { setup(result.responseCode) }
            override fun onBillingServiceDisconnected() = clock.dispatch(disconnected)
        })
    }
    override fun close() = billing.endConnection()
    override fun country(callback: (Int?, String?) -> Unit) {
        billing.getBillingConfigAsync(com.android.billingclient.api.GetBillingConfigParams.newBuilder().build()) { result, config ->
            clock.dispatch { callback(result.responseCode, config?.countryCode) }
        }
    }
    override fun feature(feature: String): Int = billing.isFeatureSupported(when (feature) {
        "subscriptions" -> BillingClient.FeatureType.SUBSCRIPTIONS
        "subscriptionsUpdate" -> BillingClient.FeatureType.SUBSCRIPTIONS_UPDATE
        "productDetails" -> BillingClient.FeatureType.PRODUCT_DETAILS
        else -> error("Unknown feature")
    }).responseCode
    private fun batch(result: BillingResult, purchases: List<Purchase>?): PlayReceiptBatch {
        if (result.responseCode != 0 || purchases == null || purchases.size > 128) return PlayReceiptBatch(if(result.responseCode == 0) null else result.responseCode)
        return runCatching { PlayReceiptBatch(0,purchases.map {
            require(it.originalJson.length <= 49152 && it.signature.length <= 2048 && it.purchaseToken.length in 1..16384 && it.products.size in 1..128)
            PlayReceipt(it.originalJson,it.signature,it.purchaseToken,it.products.toList(),it.purchaseState,it.quantity,it.isAcknowledged,it.pendingPurchaseUpdate?.let { update -> require(update.purchaseToken.length in 1..16384 && update.purchaseToken!=it.purchaseToken && update.products.size in 1..128); PlayPendingUpdate(update.purchaseToken,update.products.toList()) })
        }) }.getOrElse { PlayReceiptBatch(null) }
    }
    override fun acknowledge(token:String,callback:(Int)->Unit) {
        require(token.isNotBlank() && token.length<=16384)
        billing.acknowledgePurchase(AcknowledgePurchaseParams.newBuilder().setPurchaseToken(token).build()) { result -> clock.dispatch { callback(result.responseCode) } }
    }
    override fun consume(token:String,callback:(Int?)->Unit) {
        require(token.isNotBlank() && token.length<=16384)
        billing.consumeAsync(ConsumeParams.newBuilder().setPurchaseToken(token).build()) { result, returned ->
            clock.dispatch { callback(if(returned==token) result.responseCode else null) }
        }
    }
    override fun observe(listener: (PlayReceiptBatch)->Unit) { observer = listener }
    override fun owned(type:String,callback:(PlayReceiptBatch)->Unit) {
        require(type == "inapp" || type == "subs")
        val params = QueryPurchasesParams.newBuilder().setProductType(type).build()
        billing.queryPurchasesAsync(params) { result, purchases -> clock.dispatch { callback(batch(result,purchases)) } }
    }
    private fun mapProduct(p:ProductDetails) = PlayProduct(p.productId,p.productType,p.title,p.description,
        (p.oneTimePurchaseOfferDetailsList ?: emptyList()).map { o -> PlayOffer(o.purchaseOptionId,o.offerId,o.offerToken,o.formattedPrice,o.priceCurrencyCode,o.priceAmountMicros,o.rentalDetails != null,o.preorderDetails != null,o.rentalDetails?.rentalPeriod,o.rentalDetails?.rentalExpirationPeriod, preorderReleaseAt=o.preorderDetails?.preorderReleaseTimeMillis, preorderPresaleEndAt=o.preorderDetails?.preorderPresaleEndTimeMillis) })
    override fun launch(selection:PlaySelection,account:String,host:()->Activity?,callback:(Int?)->Unit) {
        if(selection.offer.preorder) {callback(null);return}
        val params = QueryProductDetailsParams.newBuilder().setProductList(listOf(QueryProductDetailsParams.Product.newBuilder().setProductId(selection.request.sku).setProductType(BillingClient.ProductType.INAPP).build())).build()
        var used = false
        billing.queryProductDetailsAsync(params) { result, response -> clock.dispatch {
            if (!used) {
                used = true
                val code = runCatching {
                    val p = response.productDetailsList.singleOrNull()
                    if(result.responseCode != 0 || p == null || response.unfetchedProductList.isNotEmpty() || PlayCatalog.select(selection.request,mapProduct(p)) != selection) null
                    else {
                        val activity = host()
                        if(activity == null || activity.isFinishing || activity.isDestroyed || !billing.isReady) null
                        else billing.launchBillingFlow(activity,BillingFlowParams.newBuilder().setObfuscatedAccountId(account).setProductDetailsParamsList(listOf(BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(p).setOfferToken(selection.offer.token!!).build())).build()).responseCode
                    }
                }.getOrNull()
                callback(code)
            }
        } }
    }
    private fun mapSubscription(p:ProductDetails) = PlayProduct(p.productId,p.productType,p.title,p.description,
        (p.subscriptionOfferDetails ?: emptyList()).map { o ->
            PlayOffer(o.basePlanId,o.offerId,o.offerToken,null,null,0,false,false,phases=o.pricingPhases.pricingPhaseList.map { phase ->
                PlayPhase(phase.formattedPrice,phase.priceCurrencyCode,phase.priceAmountMicros,phase.billingPeriod,phase.recurrenceMode,phase.billingCycleCount)
            },installment=o.installmentPlanDetails!=null, commitmentPayments=o.installmentPlanDetails?.installmentPlanCommitmentPaymentsCount, subsequentCommitmentPayments=o.installmentPlanDetails?.subsequentInstallmentPlanCommitmentPaymentsCount)
        })
    override fun messages(activity:Activity,callback:(Boolean?)->Unit) {
        val params=com.android.billingclient.api.InAppMessageParams.newBuilder()
            .addInAppMessageCategoryToShow(com.android.billingclient.api.InAppMessageParams.InAppMessageCategoryId.TRANSACTIONAL)
            .build()
        val submitted=billing.showInAppMessages(activity,params) { result ->
            // Only signal a refresh. A purchase token never leaves this adapter.
            clock.dispatch { callback(when(result.responseCode){0->false;1->true;else->null}) }
        }
        if(submitted.responseCode!=0) callback(null)
    }
    override fun launchSubscription(selection:PlaySelection,account:String,replacement:PlayReplacement?,host:()->Activity?,callback:(Int?)->Unit) {
        if(selection.request.kind !in playSubscriptionKinds) {callback(null);return}
        val params=QueryProductDetailsParams.newBuilder().setProductList(listOf(QueryProductDetailsParams.Product.newBuilder().setProductId(selection.request.sku).setProductType("subs").build())).build()
        var used=false
        billing.queryProductDetailsAsync(params){ result,response -> clock.dispatch {
            if(!used){used=true
                val code=runCatching {
                    val p=response.productDetailsList.singleOrNull()
                    if(result.responseCode!=0 || p==null || response.unfetchedProductList.isNotEmpty() || PlayCatalog.select(selection.request,mapSubscription(p))!=selection) null
                    else {
                        val activity=host()
                        if(activity==null || activity.isFinishing || activity.isDestroyed || !billing.isReady) null
                        else {
                            val line=BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(p).setOfferToken(selection.offer.token!!)
                            val flow=BillingFlowParams.newBuilder().setObfuscatedAccountId(account)
                            if(replacement!=null){
                                val mode=when(replacement.mode){
                                    PlayReplacementMode.withTimeProration -> 1
                                    PlayReplacementMode.chargeProratedPrice -> 2
                                    PlayReplacementMode.withoutProration -> 3
                                    PlayReplacementMode.chargeFullPrice -> 4
                                    PlayReplacementMode.deferred -> 5
                                }
                                line.setSubscriptionProductReplacementParams(BillingFlowParams.ProductDetailsParams.SubscriptionProductReplacementParams.newBuilder().setOldProductId(replacement.origin.sku).setReplacementMode(mode).build())
                                flow.setSubscriptionUpdateParams(BillingFlowParams.SubscriptionUpdateParams.newBuilder().setOldPurchaseToken(replacement.token).build())
                            }
                            billing.launchBillingFlow(activity,flow.setProductDetailsParamsList(listOf(line.build())).build()).responseCode
                        }
                    }
                }.getOrNull();callback(code)
            }
        } }
    }
    override fun query(skus: List<String>, callback: (PlayQuery) -> Unit) = queryType(skus,"inapp",callback)
    override fun querySubscriptions(skus: List<String>, callback: (PlayQuery) -> Unit) = queryType(skus,"subs",callback)
    private fun queryType(skus: List<String>, type:String, callback: (PlayQuery) -> Unit) {
        val params = QueryProductDetailsParams.newBuilder().setProductList(skus.map {
            QueryProductDetailsParams.Product.newBuilder().setProductId(it).setProductType(type).build()
        }).build()
        billing.queryProductDetailsAsync(params) { result, response ->
            val mapped = runCatching {
                PlayQuery(result.responseCode, response.productDetailsList.map { p ->
                    if(type=="subs") mapSubscription(p) else mapProduct(p)
                }, response.unfetchedProductList.map { PlayUnfetched(it.productId, it.productType, it.statusCode) })
            }.getOrElse { PlayQuery(null) }
            clock.dispatch { callback(mapped) }
        }
    }
}

/** Lazily constructed process singleton, retaining application context only. */
internal object AndroidPlayOwner {
    private var manager: PlayBillingManager? = null
    fun shared(context: Context): PlayBillingManager {
        val app = context.applicationContext
        return manager ?: AndroidPlayClock().let { clock -> PlayBillingManager({ AndroidPlayClient(app, clock) }, clock) }.also { manager = it }
    }
}

/** Optional host application configuration, not an account credential or purchase authorization. */
object PlayPurchaseConfiguration {
    @JvmStatic fun configureVerificationPublicKey(context: Context, base64X509: String): Boolean {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Configure on the main thread" }
        return AndroidPlayOwner.shared(context).verificationKey.configure(base64X509)
    }
}
