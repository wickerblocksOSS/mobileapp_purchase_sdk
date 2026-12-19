package dev.storepurchases.android

import android.app.Activity
import java.security.interfaces.RSAPublicKey
import org.json.JSONObject

/** Trusted native inputs only. Permanent-only SKU declarations must be backed by Play Console configuration.
 * The signed receipt does not attest purchase option or environment. The host supplies the allowlist through PlayPermanentAccount. */
internal class PlayPermanentScope(val context:String,val app:String,val environment:String,val subject:String,
    val account:String,val config:String,permanentProducts:Map<String,String>) {
    val permanentProducts=permanentProducts.toMap()
    fun validate() {
        if (account.length !in 1..64 || !account.matches(Regex("[A-Za-z0-9_-]+")) || permanentProducts.size !in 1..128 || permanentProducts.any { it.key.isBlank() || it.value.isBlank() }) throw EvidenceException(EvidenceFault.invalid)
    }
}
internal data class PlayReconciliation(val ingested:Int,val pending:Int,val rejected:Int,val inappComplete:Boolean,val subsComplete:Boolean,val uncertain:Boolean)
internal data class PlayLaunch(val ticket:CheckoutTicket,val code:Int?,val reconciliation:PlayReconciliation?=null,val update:PlayReceiptBatch?=null)
internal object PlayReceiptVerification {
    fun binding(scope:PlayPermanentScope,receipt:PlayReceipt):EvidenceBinding {
        scope.validate()
        if(receipt.products.size!=1 || receipt.products.single() !in scope.permanentProducts || receipt.token.isBlank() || receipt.quantity!=1) throw EvidenceException(EvidenceFault.mismatch)
        return EvidenceBinding(scope.context,scope.app,"google",scope.environment,scope.subject,LedgerIdentity.digest("google",scope.app,scope.environment,receipt.token),receipt.products)
    }
    fun purchased(scope:PlayPermanentScope,receipt:PlayReceipt,key:RSAPublicKey):VerifiedStoreObservation {
        if(receipt.state!=1) throw EvidenceException(EvidenceFault.invalid)
        val b=binding(scope,receipt)
        val claim=VerifiedStoreObservation.google(key,receipt.json,receipt.signature,b,scope.app,scope.account)
        if(claim.items.single().quantity!=receipt.quantity) throw EvidenceException(EvidenceFault.mismatch)
        return claim
    }
    fun pending(scope:PlayPermanentScope,receipt:PlayReceipt,key:RSAPublicKey):EvidenceBinding {
        if(receipt.state!=2) throw EvidenceException(EvidenceFault.invalid)
        val b=binding(scope,receipt)
        PlayEvidenceClaims.proof(key,receipt.json,receipt.signature,b,scope.app,scope.account)
        val state=JSONObject(receipt.json).opt("purchaseState")
        if(state!=4 && state!=4L) throw EvidenceException(EvidenceFault.invalid)
        return b
    }
}
/** Internal orchestration. Host must supply an authenticated scope, live resumed Activity and clock.
 * PlayPermanentRoute handles opt-in commands and delivery. An absent receipt cannot revoke ownership. */
internal class PlayPermanentPurchases(private val manager:PlayBillingManager,private val storage:SQLiteStorage,
    private val evidence:ProtectedEvidence,private val scope:PlayPermanentScope,private val main:((()->Unit)->Unit),private val now:()->Long,private val context:android.content.Context,
    pipeline:LedgerPipeline? = null, ledgerClock:()->GrantTime = { GrantTime(0,false) }) {
    private val onPermanent=pipeline?.observer(ledgerClock)
    init { if(context.applicationContext.packageName!=scope.app) throw EvidenceException(EvidenceFault.mismatch);scope.validate() }
    private fun validate(db:SQLiteStorage,sku:String,option:String?=null):List<String?> {
        scope.validate()
        val context=db.rows("SELECT app_id,provider,environment,subject_ref FROM contexts WHERE id=?",arrayOf(scope.context),1).singleOrNull()
        if(context!=listOf(scope.app,"google",scope.environment,scope.subject)) throw EvidenceException(EvidenceFault.mismatch)
        val rows=db.rows("SELECT s.id,s.purchase_option,d.id FROM store_products s JOIN product_definitions d ON d.id=s.definition_id AND d.context_id=s.context_id AND d.config_id=s.config_id JOIN config_revisions f ON f.id=s.config_id AND f.context_id=s.context_id JOIN contexts c ON c.id=s.context_id AND c.config_hash=f.hash WHERE s.context_id=? AND s.config_id=? AND s.provider='google' AND s.sku=? AND s.base_plan='' AND d.kind='nonConsumable'",arrayOf(scope.context,scope.config,sku),2)
        val row=rows.singleOrNull() ?: throw StorageException(StorageFault.constraint)
        if(row[2]!=scope.permanentProducts[sku] || row[1].isNullOrBlank() || (option!=null && row[1]!=option)) throw StorageException(StorageFault.constraint)
        return row
    }
    private fun fingerprint(s:PlaySelection):String {
        val fields=listOf(s.request.sku,s.request.kind,s.request.option,s.offer.token!!,s.offer.currency!!,s.offer.micros.toString(),s.offer.formatted!!)
        return ProtectedEvidence.sha256(fields.joinToString(""){ "${it.toByteArray(Charsets.UTF_8).size}:$it" }.toByteArray(Charsets.UTF_8))
    }
    fun launch(session:String,selectionId:String,operation:String,deadline:Long,host:()->Activity?,awaitUpdate:Boolean=false,done:(Result<PlayLaunch>)->Unit) {
        val selection=manager.selection(session,selectionId)
        if(selection==null || selection.offer.preorder || selection.request.kind!="nonConsumable" || selection.request.offerId!=null || !manager.verificationKey.available || host()==null) { done(Result.failure(StorageException(StorageFault.constraint)));return }
        val offer=fingerprint(selection)
        storage.perform({db ->
            validate(db,selection.request.sku,selection.request.option)
            val journal=CheckoutJournal(db)
            val ticket=journal.prepare(scope.context,operation,scope.permanentProducts.getValue(selection.request.sku),scope.config,offer,now(),deadline)
            // Only the caller committing a new submission marker may dispatch.
            if(ticket.state!="prepared") ticket to false else journal.markMayHaveSubmitted(journal.authorize(ticket,now(),offer,true),now(),true,offer) to true
        }) { result -> main {
            val ticket=result.getOrNull()?.first
            if(ticket==null) done(Result.failure(result.exceptionOrNull()!!))
            else if(result.getOrThrow().second!=true) done(Result.success(PlayLaunch(ticket,null)))
            else if(awaitUpdate) manager.launchPermanent(session,selectionId,selection,scope.account,
                { if(now()<ticket.deadline) host() else null }) { code,update ->
                    done(Result.success(PlayLaunch(ticket,code,update=update)))
                }
            else manager.launchSelected(session,selectionId,selection,scope.account,{ if(now()<ticket.deadline) host() else null }) { code ->
                // Even cancellation / already-owned may be uncorrelated; preserve uncertainty. No automatic retry.
                if(code==0) done(Result.success(PlayLaunch(ticket,code)))
                else storage.perform({db -> CheckoutJournal(db).observe(ticket,now(),CheckoutOutcome.uncertain) }) { changed -> main {
                    val uncertain=changed.getOrNull()
                    if(uncertain==null) done(Result.failure(changed.exceptionOrNull()!!))
                    else reconcile { recovery -> done(Result.success(PlayLaunch(uncertain,code,recovery.getOrNull()))) }
                } }
            }
        } }
    }
    /** Only a trusted correlation authority may resolve a checkout. SKU equality alone is insufficient. */
    fun resolve(ticket:CheckoutTicket,receipt:PlayReceipt,correlates:(CheckoutTicket,String)->Boolean,done:(Result<CheckoutTicket>)->Unit) {
        val key=runCatching { manager.verificationKey.requireKey() }.getOrElse { done(Result.failure(EvidenceException(EvidenceFault.keyUnavailable)));return }
        storage.perform({db ->
            val claim=PlayReceiptVerification.purchased(scope,receipt,key)
            val sku=claim.items.single().sku
            val mapping=validate(db,sku)
            if(ticket.context!=scope.context || ticket.config!=scope.config || ticket.product!=mapping[2] || !correlates(ticket,claim.binding.identityDigest)) throw EvidenceException(EvidenceFault.mismatch)
            val ingested=TransactionReducer(db,evidence).ingest(claim,now(),mapping[0],onPermanent=onPermanent)
            val tx=ingested.transactionId ?: throw EvidenceException(EvidenceFault.missing)
            CheckoutJournal(db).observe(ticket,now(),CheckoutOutcome.verifiedResolved,tx) {
                EvidenceLedger(db,evidence).load(claim.binding,tx).contentEquals(claim.proof)
            }
        }) { result -> main { done(result) } }
    }
    /** Create an acknowledgement intent only if existing confirmed delivery and exact protected proof pass scheduler checks. */
    fun acknowledgementIntent(receipt:PlayReceipt,transaction:String,deadline:Long?,done:(Result<String>)->Unit) {
        val key=runCatching { manager.verificationKey.requireKey() }.getOrElse { done(Result.failure(EvidenceException(EvidenceFault.keyUnavailable)));return }
        storage.perform({db ->
            val claim=PlayReceiptVerification.purchased(scope,receipt,key)
            validate(db,claim.items.single().sku)
            if(receipt.acknowledged) throw StorageException(StorageFault.constraint)
            val scheduler=CompletionScheduler(db) { origin ->
                origin.context==scope.context && origin.transaction==transaction && origin.provider=="google" && origin.action=="acknowledge" &&
                    EvidenceLedger(db,evidence).load(claim.binding,transaction).contentEquals(claim.proof)
            }
            scheduler.request(scope.context,transaction,"acknowledge",now(),deadline)
        }) { result -> main {
            // Commit precedes scheduling; explicit host recovery scan covers interrupted enqueue.
            if(context.applicationContext is PlayAcknowledgementHost) result.getOrNull()?.let { runCatching { PlayAcknowledgementWork.enqueue(context,it) } }
            done(result)
        } }
    }
    fun reconcile(done:(Result<PlayReconciliation>)->Unit) {
        val key=runCatching { manager.verificationKey.requireKey() }.getOrElse { done(Result.failure(EvidenceException(EvidenceFault.keyUnavailable)));return }
        manager.ownership { batch -> storage.perform({db ->
            var ingested=0;var pending=0;var rejected=0
            val reducer=TransactionReducer(db,evidence)
            for(receipt in batch.receipts) {
                try {
                    val sku=receipt.products.singleOrNull() ?: throw EvidenceException(EvidenceFault.mismatch)
                    val mapping=validate(db,sku)
                    when(receipt.state) {
                        1 -> { val claim=PlayReceiptVerification.purchased(scope,receipt,key)
                            reducer.ingest(claim,now(),mapping[0],onPermanent=onPermanent);ingested++ }
                        2 -> { reducer.recordHint(PlayReceiptVerification.pending(scope,receipt,key),"pending",now());pending++ }
                        else -> rejected++
                    }
                } catch(_:EvidenceException) { rejected++ } catch(e:StorageException) { if(e.fault!=StorageFault.constraint) throw e;rejected++ }
            }
            PlayReconciliation(ingested,pending,rejected,batch.inappComplete,batch.subsComplete,batch.uncertain || rejected>0)
        }) { result -> main { done(result) } } }
    }
}
