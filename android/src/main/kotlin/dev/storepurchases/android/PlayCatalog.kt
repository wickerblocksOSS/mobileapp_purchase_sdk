package dev.storepurchases.android

import java.math.BigDecimal
import java.util.UUID

internal data class PlayProductRequest(val sku: String, val kind: String, val option: String, val offerId: String? = null)
internal data class PlayOffer(val option: String?, val offerId: String?, val token: String?, val formatted: String?,
    val currency: String?, val micros: Long, val rental: Boolean, val preorder: Boolean, val rentalPeriod: String? = null, val rentalExpirationPeriod: String? = null, val phases: List<PlayPhase> = emptyList(), val installment: Boolean = false, val commitmentPayments: Int? = null, val subsequentCommitmentPayments: Int? = null, val preorderReleaseAt: Long? = null, val preorderPresaleEndAt: Long? = null)
internal data class PlayPhase(val formatted:String,val currency:String,val micros:Long,val period:String,val recurrence:Int,val cycles:Int)
internal data class PlayProduct(val sku: String, val type: String, val title: String, val description: String, val offers: List<PlayOffer>)
internal data class PlayUnfetched(val sku: String, val type: String, val code: Int)
internal data class PlayQuery(val code: Int?, val products: List<PlayProduct> = emptyList(), val unfetched: List<PlayUnfetched> = emptyList())
internal data class PlaySelection(val request: PlayProductRequest, val product: PlayProduct, val offer: PlayOffer)
internal data class PlayCatalogReply(val code: Int?, val payload: Map<String, Any?>? = null, val fault: String? = null)

/** Exact requested option AND offer. No fallback, including for rental and discount selections. */
internal val playSubscriptionKinds = setOf("autoRenewing", "prepaid", "installment")
internal object PlayCatalog {
    fun select(request: PlayProductRequest, product: PlayProduct): PlaySelection? {
        if (product.sku != request.sku || product.type != (if(request.kind in playSubscriptionKinds) "subs" else "inapp") || product.title.isBlank() || product.title.length > 512 || product.description.length > 2048) return null
        val offer = product.offers.filter { it.option == request.option && it.offerId == request.offerId }.singleOrNull() ?: return null
        if (request.kind in playSubscriptionKinds) {
            if (offer.token.isNullOrBlank() || offer.token.length>4096 || offer.rental || offer.preorder || offer.phases.size !in 1..16) return null
            val phases=offer.phases
            if (phases.last().micros<=0 || phases.dropLast(1).any{it.recurrence!=2} || phases.any{it.currency!=phases.last().currency || it.currency=="XXX" || !it.currency.matches(Regex("[A-Z]{3}")) || it.formatted.isBlank() || it.formatted.length>256 || it.micros<0 || (!validPeriod(it.period) || it.period.contains("T")) || (if(it.recurrence in setOf(1,3)) it.cycles!=0 else it.recurrence!=2 || it.cycles !in 1..10000)}) return null
            if (request.kind=="prepaid") {
                if (offer.installment || phases.last().recurrence!=3) return null
            } else if (phases.last().recurrence!=1) return null
            if (request.kind=="installment") {
                if (!offer.installment || (offer.commitmentPayments ?: 0) !in 1..10000 || (offer.subsequentCommitmentPayments ?: -1) !in 0..10000) return null
            } else if (offer.installment || offer.commitmentPayments!=null || offer.subsequentCommitmentPayments!=null) return null
            return PlaySelection(request,product.copy(offers=emptyList()),offer.copy(phases=phases.toList()))
        }
        if (offer.phases.isNotEmpty() || offer.installment) return null
        if (request.kind !in setOf("consumable", "nonConsumable", "rental") || offer.rental != (request.kind == "rental") || offer.token.isNullOrBlank() || offer.token.length > 4096 || offer.formatted.isNullOrBlank() || offer.formatted.length > 256 || offer.currency?.matches(Regex("[A-Z]{3}")) != true || offer.currency == "XXX" || offer.micros <= 0) return null
        if (offer.preorder) {
            if (offer.rental || offer.preorderReleaseAt == null || offer.preorderPresaleEndAt == null || offer.preorderReleaseAt !in 1..9007199254740991L || offer.preorderPresaleEndAt !in 1..offer.preorderReleaseAt) return null
        } else if (offer.preorderReleaseAt != null || offer.preorderPresaleEndAt != null) return null
        if (offer.rental && (!validPeriod(offer.rentalPeriod) || (offer.rentalExpirationPeriod != null && !validPeriod(offer.rentalExpirationPeriod)))) return null
        if (!offer.rental && (offer.rentalPeriod != null || offer.rentalExpirationPeriod != null)) return null
        // Retain only the selected offer, never unrelated offer tokens or ProductDetails.
        return PlaySelection(request, product.copy(offers = emptyList()), offer)
    }
    // Store-supplied ISO 8601 duration text, not a computed expiry. Reject zero/empty periods.
    private fun validPeriod(value: String?): Boolean = value != null && value.length in 2..64 &&
        value.matches(Regex("P(?=.+)(?:[0-9]+Y)?(?:[0-9]+M)?(?:[0-9]+W)?(?:[0-9]+D)?(?:T(?=.+)(?:[0-9]+H)?(?:[0-9]+M)?(?:[0-9]+(?:\\.[0-9]+)?S)?)?")) && value.any { it in '1'..'9' }
    fun row(selection: PlaySelection, id: String): Map<String, Any?> = with(selection) {
        if(request.kind in playSubscriptionKinds) mapOf("sku" to request.sku,"kind" to request.kind,"basePlanId" to request.option,"offerId" to offer.offerId,"title" to product.title,"description" to product.description,"selectionId" to id,"pricingPhases" to offer.phases.map { phase -> mapOf("price" to mapOf("amountDecimal" to BigDecimal.valueOf(phase.micros,6).stripTrailingZeros().toPlainString(),"currency" to phase.currency,"displayPrice" to phase.formatted),"billingPeriod" to phase.period,"recurrence" to when(phase.recurrence){1->"infiniteRecurring";2->"finiteRecurring";else->"nonRecurring"},"cycleCount" to phase.cycles.takeIf{phase.recurrence==2}) }) + (if(request.kind=="installment") mapOf("commitmentPayments" to offer.commitmentPayments,"subsequentCommitmentPayments" to offer.subsequentCommitmentPayments) else emptyMap())
        else mapOf("sku" to request.sku, "kind" to request.kind, "purchaseOptionId" to request.option,
            "title" to product.title, "description" to product.description, "selectionId" to id,
            "price" to mapOf("amountDecimal" to BigDecimal.valueOf(offer.micros, 6).stripTrailingZeros().toPlainString(),
                "currency" to offer.currency, "displayPrice" to offer.formatted)) +
            (if (request.offerId != null || offer.rental) mapOf("offerId" to offer.offerId, "rentalPeriod" to offer.rentalPeriod, "rentalExpirationPeriod" to offer.rentalExpirationPeriod) else emptyMap()) + (if (offer.preorder) mapOf("preorderReleaseAt" to offer.preorderReleaseAt,"preorderPresaleEndAt" to offer.preorderPresaleEndAt) else emptyMap())
    }
    fun parse(payload: Map<String, Any?>, appId: String): List<PlayProductRequest>? {
        if (payload.keys != setOf("appId", "products") || payload["appId"] != appId) return null
        val rows = payload["products"] as? List<*> ?: return null
        if (rows.size !in 1..8) return null
        val requests = rows.map { raw ->
            val row = WireProtocol.map(raw) ?: return null
            val kind = row["kind"] as? String ?: return null
            val selector=if(kind in playSubscriptionKinds) "basePlanId" else "purchaseOptionId"
            if (row.keys != setOf("sku", "kind", selector) && row.keys != setOf("sku", "kind", selector, "offerId")) return null
            val offerId = if (row.containsKey("offerId")) WireProtocol.id(row["offerId"]) ?: return null else null
            val sku = WireProtocol.id(row["sku"]) ?: return null
            val option = WireProtocol.id(row[selector]) ?: return null
            if (kind !in setOf("consumable", "nonConsumable", "rental") + playSubscriptionKinds) return null
            PlayProductRequest(sku, kind, option, offerId)
        }
        return requests.takeIf { it.map { r -> r.sku }.toSet().size == it.size && it.map{r->r.kind in playSubscriptionKinds}.distinct().size==1 }
    }
}

/** Engine attachment identity is not foreground permission. Rotation invalidates all tickets. */
internal class PlayActivityFence {
    private var generation = 0L
    private var attached = false
    fun attach() { generation++; attached = true }
    fun detach() { generation++; attached = false }
    fun ticket(): Long? = generation.takeIf { attached }
    fun permits(ticket: Long, resumed: Boolean, mainThread: Boolean): Boolean = attached && ticket == generation && resumed && mainThread
}

/** A validated plan is NOT launch authority. Bundles require a multi-line durable journal.
 * Quantities in Play's cart are customer-selected; signed/backend quantities, not the request,
 * determine delivery. A mismatch is explicit and cannot resolve a checkout automatically. */
internal data class OneTimeLine(val sku:String,val kind:String,val quantity:Int)
internal object OneTimePlan {
    fun compatible(lines:List<OneTimeLine>):Boolean {
        if(lines.size !in 1..8 || lines.map{it.sku}.distinct().size!=lines.size || lines.any{it.sku.isBlank() || it.quantity<=0 || it.kind !in setOf("consumable","nonConsumable","rental") || (it.kind!="consumable" && it.quantity!=1)}) return false
        return lines.size==1 || (lines.none{it.kind=="rental"} && lines.map{it.kind}.distinct().size==1)
    }
    // Requires independently authenticated per-line facts. Never expand a token-level quantity
    // across multiple SKUs or infer a quantity from the requested cart.
    fun matches(requested:List<OneTimeLine>,verified:List<OneTimeLine>):Boolean =
        compatible(requested) && compatible(verified) && requested.toSet()==verified.toSet()
    fun rentalStatus(verifiedStart:Long?,verifiedExpiry:Long?,trustedNow:Long?):String {
        if(verifiedStart==null || verifiedExpiry==null || trustedNow==null || verifiedStart<0 || verifiedExpiry<=verifiedStart || trustedNow<0) return "unknown"
        return when {trustedNow>=verifiedExpiry -> "expired"; trustedNow<verifiedStart -> "inactive"; else -> "active"}
    }
}
