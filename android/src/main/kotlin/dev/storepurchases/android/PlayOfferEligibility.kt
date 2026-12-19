package dev.storepurchases.android

/** Native-only authorization seam. Play returning an offer is not sufficient for
 * developer-determined eligibility. No signature/token/authorization goes to Dart. */
internal class PlaySubscriptionScope(val context:String,val app:String,val environment:String,val subject:String,val account:String,val config:String)
internal enum class PlayOfferDecision { eligible, ineligible, unknown }
internal data class PlayOfferAuthorization(val context:String,val app:String,val environment:String,val subject:String,val config:String,val account:String,val session:String,val operation:String,val selection:PlaySelection,val issuedAt:Long,val expiresAt:Long,val decision:PlayOfferDecision)
internal object PlayOfferEligibility {
    fun permits(scope:PlaySubscriptionScope,session:String,operation:String,selection:PlaySelection,now:Long,authorization:PlayOfferAuthorization?,verify:((PlayOfferAuthorization)->Boolean)?):Boolean {
        // Base plans have no developer-determined offer ID; existing checkout guards still apply.
        if(selection.request.offerId==null) return true
        val a=authorization ?: return false
        if(verify==null || a.decision!=PlayOfferDecision.eligible || a.context!=scope.context || a.app!=scope.app || a.environment!=scope.environment || a.subject!=scope.subject || a.config!=scope.config || a.account!=scope.account || a.session!=session || a.operation!=operation || a.selection!=selection || a.issuedAt<0 || now<a.issuedAt || now>=a.expiresAt || a.expiresAt>9_007_199_254_740_991L || a.expiresAt-a.issuedAt>300_000) return false
        return runCatching { verify(a) }.getOrDefault(false)
    }
}
