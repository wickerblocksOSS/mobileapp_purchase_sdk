package dev.storepurchases.android

import android.app.Activity
import android.content.Context

/** Main-dispatcher orchestration. SQLite, proof checks and vault access stay
 * on the storage executor. Only redacted, scoped replies reach Flutter. */
internal class PlayPermanentRoute(
    private val app:Context,private val host:PlayPermanentHost,private val account:PlayPermanentAccount,
    private val db:SQLiteStorage,private val manager:PlayBillingManager,private val request:WireProtocol.Request,
    private val main:(()->Unit)->Unit,private val current:()->Boolean,private val activity:()->Activity?,
    private val reply:(Map<String,Any?>?,String)->Unit,
    private val vault:(SQLiteStorage)->ProtectedEvidence={ storage ->
        ProtectedEvidence(KeystoreEvidenceVault(app,storage.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")))
    },
    private val enqueue:(String)->Unit={ PlayAcknowledgementWork.enqueue(app,it) }
) {
    private var finished=false
    private var alreadyOwned=false
    private val session=request.sessionId!!
    private val operation=request.operationId!!
    private val sku=request.payload["sku"] as? String
    private val product=account.catalog.entries.singleOrNull { it.value.sku==sku }
    private fun live()=runCatching { host.activePlayAccount()===account && current() }.getOrDefault(false)
    private fun now()=host.acknowledgementTimeMillis()?.takeIf { it in 0..WireProtocol.MAX_INTEGER }
        ?: throw StorageException(StorageFault.constraint)
    private fun finish(payload:Map<String,Any?>?=null,code:String="notReady") {
        if(finished) return
        finished=true
        if(!live()) reply(null,"contextMismatch")
        else reply(payload?.plus(mapOf("operationId" to operation,"method" to request.method,
            "sessionId" to session,"contextId" to request.contextId,"epoch" to request.epoch)),code)
    }
    private fun <T> sql(body:(SQLiteStorage)->T,next:(T)->Unit) {
        db.perform({ storage ->
            if(host.activePlayAccount()!==account) throw StorageException(StorageFault.constraint)
            body(storage)
        }) { result -> main {
            if(!live() || result.isFailure) finish()
            else try { next(result.getOrThrow()) } catch(_:Exception) { finish() }
        } }
    }
    fun run() {
        if(!live() || request.contextId!=account.handle || app.packageName!=account.packageName ||
            request.payload["intent"]!="playPermanentV1" || request.payload["mode"]!="local" ||
            request.payload["provider"]!="google" || !manager.verificationKey.configure(account.verificationPublicKey)) {
            finish();return
        }
        val purchase=request.method=="purchase"
        if(purchase || request.method=="queryOwnership") {
            if(product==null || request.payload["kind"]!="nonConsumable" ||
                product.value.purchaseOptionId!=request.payload["purchaseOptionId"] ||
                (purchase && (product.key!=request.payload["productKey"] || WireProtocol.integer(request.payload["quantity"])!=1L))) {
                finish(code="invalidRequest");return
            }
        }
        if(purchase) {
            val selection=request.payload["selection"] as? String
            val chosen=selection?.let { manager.selection(session,it) }
            if(chosen==null || chosen.request.sku!=sku || chosen.request.option!=product?.value?.purchaseOptionId ||
                chosen.request.kind!="nonConsumable" || chosen.offer.rental || chosen.offer.preorder || chosen.request.offerId!=null) {
                finish(code="offerChanged");return
            }
            if(activity()==null) {finish();return}
        }
        val key=manager.verificationKey.requireKey()
        sql({ s -> account.prepare(s,now()); vault(s) }) { evidence ->
            val ledger=PlayPermanentLedger(db,evidence,account,key,host)
            if(!purchase) refresh(ledger,null,0)
            else {
                val coordinator=PlayPermanentPurchases(manager,db,evidence,account.scope,main,::now,app)
                coordinator.launch(session,request.payload["selection"] as String,operation,now()+300000,
                    { if(live()) activity() else null },awaitUpdate=true) { outcome ->
                    val launch=outcome.getOrNull()
                    if(launch==null || !live()) finish()
                    else sql({ ledger.correlate(launch,now()) }) { ticket ->
                        alreadyOwned=launch.code==7 || launch.update?.code==7
                        if(ticket.state=="cancelledConfirmed") checkout(ticket)
                        else refresh(ledger,ticket,0)
                    }
                }
            }
        }
    }
    private fun checkout(ticket:CheckoutTicket) {
        sql({ s ->
            val state=CheckoutJournal(s).current(account.id,ticket.id).state
            mapOf("alreadyOwned" to alreadyOwned,"attemptId" to ticket.id,"observedAtMs" to now(),"ledgerRevision" to LedgerRepository(s).currentRevision(),
                "state" to if(state in setOf("resolved","failedBeforeSubmission","cancelledConfirmed","pending")) state else "submissionUnknown")
        }) { finish(it) }
    }
    private fun refresh(ledger:PlayPermanentLedger,ticket:CheckoutTicket?,retry:Int) {
        if(!live()) {finish();return}
        manager.acknowledgementSnapshot { snapshot ->
            if(!live()) finish()
            else if(snapshot==null || !manager.acknowledgementSnapshotCurrent(snapshot)) {
                // Reconnect for an ownership query only. Never relaunch a sheet.
                if(retry==0) refresh(ledger,ticket,1)
                else if(ticket!=null) checkout(ticket) else finish(code="storeUnavailable")
            } else {
                val receipts=snapshot.receipts.filter { it.products.any { key -> key in account.definitions } &&
                    (sku==null || sku in it.products) }
                sql({ storage ->
                    val jobs=mutableSetOf<String>()
                    val keys=mutableSetOf<String>()
                    var pending=0
                    var rejected=0
                    for(group in receipts.groupBy { it.token }.values) {
                        val receipt=group.first()
                        if(group.any { it.json!=receipt.json || it.signature!=receipt.signature || it.state!=receipt.state ||
                            it.products!=receipt.products || it.acknowledged!=receipt.acknowledged || it.quantity!=receipt.quantity || it.pendingUpdate!=null }) {
                            rejected++; continue
                        }
                        try {
                            val delivery=ledger.apply(receipt,now())
                            if(delivery.pending) pending++ else keys.add(delivery.product)
                            delivery.job?.let(jobs::add)
                        } catch(_:EvidenceException) { rejected++ }
                    }
                    jobs to mapOf("ledgerRevision" to LedgerRepository(storage).currentRevision(),"productKeys" to keys.sorted(),
                        "pending" to pending,"awaitingAcknowledgement" to jobs.size,"rejected" to rejected,"truncated" to false)
                }) { (jobs,report) ->
                    jobs.forEach(enqueue)
                    if(ticket!=null) checkout(ticket)
                    else if(manager.acknowledgementSnapshotCurrent(snapshot)) finish(report)
                    else if(retry==0) refresh(ledger,null,1) else finish(code="storeUnavailable")
                }
            }
        }
    }
}
