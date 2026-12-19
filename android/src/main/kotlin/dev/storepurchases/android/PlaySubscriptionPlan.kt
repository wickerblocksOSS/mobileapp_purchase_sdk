package dev.storepurchases.android

/** Candidate single-item replacement modes. Eligibility comes from trusted configuration and
 * current authoritative ownership, never a price comparison or a local receipt alone. */
internal enum class PlayReplacementMode { withTimeProration, chargeProratedPrice, withoutProration, chargeFullPrice, deferred }
internal data class PlayReplacementOrigin(val context:String,val sku:String,val basePlan:String,val identityDigest:String,val verifiedAt:Long,val paidUntil:Long,val pending:Boolean,val upgrade:Boolean=false,val kind:String="autoRenewing",val allowExtendAfter:Long?=null)
internal object PlaySubscriptionPlan {
    fun permits(context:String, origin:PlayReplacementOrigin, target:PlaySelection, mode:PlayReplacementMode,
                allowedModes:Set<PlayReplacementMode>, now:Long, maxAge:Long, serverRequiredProof:()->Boolean):Boolean {
        if (context!=origin.context || context.isBlank() || origin.sku.isBlank() || origin.basePlan.isBlank() ||
            !origin.identityDigest.matches(Regex("[0-9a-f]{64}")) || origin.pending || now<0 || origin.verifiedAt !in 0..now ||
            maxAge<=0 || now-origin.verifiedAt>=maxAge || now>=origin.paidUntil || mode !in allowedModes ||
            target.request.kind !in playSubscriptionKinds || target.product.type!="subs" || origin.kind !in playSubscriptionKinds) return false
        if(target.request.kind=="prepaid") {
            if(mode!=PlayReplacementMode.chargeFullPrice) return false
            if(origin.kind=="prepaid" && origin.sku==target.request.sku && origin.basePlan==target.request.option && (origin.allowExtendAfter==null || origin.allowExtendAfter<0 || now<origin.allowExtendAfter)) return false
            return serverRequiredProof()
        }
        if(target.request.kind=="installment" || origin.kind!="autoRenewing" || (origin.sku==target.request.sku && origin.basePlan==target.request.option)) return false
        if(origin.sku==target.request.sku && mode !in setOf(PlayReplacementMode.chargeFullPrice,PlayReplacementMode.withoutProration)) return false
        if(mode==PlayReplacementMode.chargeProratedPrice && !origin.upgrade) return false
        return serverRequiredProof()
    }
    /** Local ownership is not a lifecycle fact, including a signed and acknowledged receipt. */
    fun localLifecycle(receipt:PlayReceipt):String = if(receipt.state==2 || receipt.pendingUpdate!=null) "pending" else "unknown"
}

/** Token is native-only. The host authority must prove it corresponds to the origin digest. */
internal class PlayReplacement(val origin:PlayReplacementOrigin,val token:String,val mode:PlayReplacementMode,val allowedModes:Set<PlayReplacementMode>,val maxAge:Long)
