package dev.storepurchases.android

import android.app.Activity

/** Sensitive native-only receipt. Never log or serialize to Flutter. */
internal class PlayReceipt(val json:String,val signature:String,val token:String,val products:List<String>,val state:Int,val quantity:Int,val acknowledged:Boolean,val pendingUpdate:PlayPendingUpdate?=null)
/** Unverified transport hint only. Never grants access or authorizes settlement. */
internal class PlayPendingUpdate(val token:String,val products:List<String>)
internal class PlayReceiptBatch(val code:Int?,val receipts:List<PlayReceipt> = emptyList())
internal class PlayOwnership(val receipts:List<PlayReceipt>,val inappComplete:Boolean,val subsComplete:Boolean,val uncertain:Boolean)
internal interface PlayPurchaseClient {
    fun observe(listener:(PlayReceiptBatch)->Unit)
    fun owned(type:String,callback:(PlayReceiptBatch)->Unit)
    fun launch(selection:PlaySelection,account:String,host:()->Activity?,callback:(Int?)->Unit)
}

internal class PlayAckSnapshot(val generation:Long,val updateEpoch:Long,val at:Long,val receipts:List<PlayReceipt>,val type:String="inapp") { var consumed=false; private set; fun consume(){consumed=true} }
internal interface PlayAcknowledgementClient { fun acknowledge(token:String,callback:(Int)->Unit) }

/** WorkManager retry window is a minimum, not a promise. No hardcoded purchase deadline. */
internal object AckRetryWindow {
    fun deadlineAtRisk(now:Long,deadline:Long?,attempt:Int):Boolean = deadline?.let {
        now>=it || it-now <= (30_000L shl attempt.coerceIn(0,7))
    } ?: false
}

internal interface PlayConsumptionClient { fun consume(token:String,callback:(Int?)->Unit) }

internal interface PlaySubscriptionClient {
    fun launchSubscription(selection:PlaySelection,account:String,replacement:PlayReplacement?,host:()->Activity?,callback:(Int?)->Unit)
}
