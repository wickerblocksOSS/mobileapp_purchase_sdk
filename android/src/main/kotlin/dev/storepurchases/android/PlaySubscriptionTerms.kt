package dev.storepurchases.android

/** Server-reported commitment, not a paid-through date. Zero subsequent payments means
 * conversion to an ordinary recurring plan after the initial commitment. */
internal data class PlayCommitment(val initialPayments:Int?,val subsequentPayments:Int?,val remainingPayments:Int?,val cancellationScheduled:Boolean?)
internal object PlaySubscriptionTerms {
    private const val DAY=86_400_000L
    /** Production deadline estimate; null means unknown or no settlement authorized.
     * Duration is authenticated purchased plan duration, not catalog period or combined top-up access.
     * An authenticated explicit deadline takes precedence (including sandbox). */
    fun acknowledgementDeadline(kind:String,purchased:Boolean,purchasedAt:Long?,durationMs:Long?,authoritativeDeadline:Long?):Long? {
        if(kind !in playSubscriptionKinds || !purchased || purchasedAt==null || purchasedAt<0) return null
        if(authoritativeDeadline!=null) return authoritativeDeadline.takeIf{it>purchasedAt}
        val window=if(kind=="prepaid") {
            val duration=durationMs?.takeIf{it>0} ?: return null
            if(duration<7*DAY) duration/2 else 3*DAY
        } else 3*DAY
        if(window<=0 || purchasedAt>Long.MAX_VALUE-window) return null
        return purchasedAt+window
    }
    /** No invented commitment, auto-renewal or grace for prepaid. Unknown installment details
     * may be retained as unknown; they cannot establish active status or scheduled cancellation. */
    fun valid(kind:String,status:String,autoRenew:Boolean?,commitment:PlayCommitment?):Boolean {
        if(kind !in playSubscriptionKinds) return false
        if(kind=="prepaid") return commitment==null && autoRenew!=true && status !in setOf("grace","billingRetry","accountHold","paused")
        if(kind!="installment") return commitment==null
        if(commitment==null) return status in setOf("unknown","pending","expired","revoked")
        val initial=commitment.initialPayments ?: return false
        val subsequent=commitment.subsequentPayments ?: return false
        val remaining=commitment.remainingPayments ?: return false
        if(initial !in 1..10000 || subsequent !in 0..10000 || remaining !in 0..maxOf(initial,subsequent)) return false
        // Scheduled cancellation is not immediate cancellation while payments remain.
        if(commitment.cancellationScheduled==true && remaining>0 && status=="cancelled") return false
        return true
    }
}
