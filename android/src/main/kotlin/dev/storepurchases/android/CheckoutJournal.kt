package dev.storepurchases.android

import java.util.UUID

internal data class CheckoutTicket(val id:String,val context:String,val operation:String,val product:String,val config:String,val offer:String,val generation:Long,val deadline:Long,val state:String)
internal enum class CheckoutOutcome { localAbandon, storeCancelled, pending, uncertain, verifiedResolved }
/** Executor-only; adapter must recheck live Activity and offer immediately before dispatch. */
internal class CheckoutJournal(private val db:SQLiteStorage) {
    private fun requireValid(ok:Boolean) { if(!ok) throw StorageException(StorageFault.constraint) }
    private fun valid(v:String)=v.isNotEmpty() && v.toByteArray(Charsets.UTF_8).size<=512 && '\u0000' !in v
    private fun n(v:String?)=v?.toLongOrNull()?.takeIf{it in 0..9_007_199_254_740_991L} ?: throw StorageException(StorageFault.corrupt)
    private fun read(context:String,id:String):CheckoutTicket {
        val r=db.rows("SELECT id,context_id,operation_id,product_id,config_id,offer_fingerprint,generation,deadline,state FROM checkout_attempts WHERE context_id=? AND id=?",arrayOf(context,id),1).firstOrNull() ?: throw StorageException(StorageFault.constraint)
        return CheckoutTicket(r[0]!!,r[1]!!,r[2]!!,r[3]!!,r[4]!!,r[5]!!,n(r[6]),n(r[7]),r[8]!!)
    }
    private fun event(t:CheckoutTicket,now:Long,rev:Long)=db.execute("INSERT INTO event_outbox VALUES(?,?,?,'checkoutChanged',?,?,?)",arrayOf(rev.toString(),UUID.randomUUID().toString(),t.context,t.id,"{\"state\":\"${t.state}\"}",now.toString()))
    private class Existing(val ticket:CheckoutTicket):RuntimeException()
    fun prepare(context:String,operation:String,product:String,config:String,offer:String,now:Long,deadline:Long):CheckoutTicket {
        requireValid(listOf(context,operation,product,config).all(::valid) && Regex("[0-9a-f]{64}").matches(offer) && now in 0..9_007_199_254_740_991L && deadline in 0..9_007_199_254_740_991L)
        var result:CheckoutTicket?=null
        try { LedgerRepository(db).write { rev ->
            db.rows("SELECT id FROM checkout_attempts WHERE context_id=? AND operation_id=?",arrayOf(context,operation),1).firstOrNull()?.get(0)?.let { old ->
                val t=read(context,old); requireValid(t.product==product && t.config==config && t.offer==offer); throw Existing(t)
            }
            requireValid(deadline>now)
            requireValid(db.rows("SELECT p.id FROM product_definitions p JOIN config_revisions f ON f.id=p.config_id AND f.context_id=p.context_id JOIN contexts c ON c.id=p.context_id AND c.config_hash=f.hash WHERE p.context_id=? AND p.id=? AND p.config_id=?",arrayOf(context,product,config),1).size==1)
            requireValid(db.rows("SELECT id FROM checkout_attempts WHERE state IN ('unknown','prepared','presentationAuthorized','mayHaveSubmitted','pending','submissionUnknown') LIMIT 1",emptyArray(),1).isEmpty())
            val id=UUID.randomUUID().toString()
            db.execute("INSERT INTO checkout_attempts(id,context_id,product_id,offer_fingerprint,state,operation_id,generation,submission_boundary,created_at,deadline,config_id) VALUES(?,?,?,?,'prepared',?,1,0,?,?,?)",arrayOf(id,context,product,offer,operation,now.toString(),deadline.toString(),config))
            val t=read(context,id); event(t,now,rev); result=t
        } } catch(e:Existing) { return e.ticket }
        return result ?: throw StorageException(StorageFault.corrupt)
    }
    // The association is committed before delivery. Only a verified signed
    // callback followed by the same token in owned purchases can resolve it.
    fun bindPlay(t:CheckoutTicket,digest:String,now:Long,pending:Boolean):CheckoutTicket {
        requireValid(t.state=="mayHaveSubmitted" && EvidenceReference.isDigest(digest))
        return change(t,now,if(pending) "pending" else "submissionUnknown",true,playDigest=digest)
    }
    fun launchRejected(t:CheckoutTicket,now:Long):CheckoutTicket {
        requireValid(t.state=="mayHaveSubmitted")
        return change(t,now,"failedBeforeSubmission",false)
    }
    fun current(context:String,id:String)=read(context,id)
    private fun change(t:CheckoutTicket,now:Long,next:String,boundary:Boolean,prelaunch:Boolean=false,validate:(()->Boolean)?=null,resolution:String?=null,playDigest:String?=null):CheckoutTicket {
        requireValid(now in 0..9_007_199_254_740_991L && t.generation<9_007_199_254_740_991L)
        var result:CheckoutTicket?=null
        LedgerRepository(db).write { rev ->
            requireValid(read(t.context,t.id)==t)
            if(prelaunch) requireValid(now<t.deadline && db.rows("SELECT f.id FROM config_revisions f JOIN contexts c ON c.id=f.context_id AND c.config_hash=f.hash WHERE f.id=? AND f.context_id=?",arrayOf(t.config,t.context),1).size==1)
            if(validate!=null) requireValid(validate())
            db.execute("UPDATE checkout_attempts SET state=?,generation=generation+1,submission_boundary=? WHERE id=? AND context_id=? AND generation=?",arrayOf(next,if(boundary) "1" else "0",t.id,t.context,t.generation.toString()))
            val updated=read(t.context,t.id)
            if(playDigest!=null) db.execute("INSERT INTO observations(id,context_id,source,source_event_key,status,observed_at,source_version,created_revision) VALUES(?,?,'playCallback',?,'pending',?,0,?)",arrayOf("play-"+t.id,t.context,playDigest,now.toString(),rev.toString()))
            if(resolution!=null) db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,evidence_ref,status,observed_at,source_version,created_revision) SELECT ?,context_id,id,'checkoutResolution',store_identity_digest,evidence_ref,verification_state,?,source_revision,? FROM transactions WHERE context_id=? AND id=?",arrayOf(t.id,now.toString(),rev.toString(),t.context,resolution))
            event(updated,now,rev); result=updated
        }
        return result ?: throw StorageException(StorageFault.corrupt)
    }
    fun authorize(t:CheckoutTicket,now:Long,freshOffer:String,hostEligible:Boolean):CheckoutTicket {
        requireValid(t.state=="prepared" && hostEligible && freshOffer==t.offer); return change(t,now,"presentationAuthorized",false,true)
    }
    fun markMayHaveSubmitted(t:CheckoutTicket,now:Long,hostEligible:Boolean,freshOffer:String):CheckoutTicket {
        requireValid(t.state=="presentationAuthorized" && hostEligible && freshOffer==t.offer); return change(t,now,"mayHaveSubmitted",true,true)
    }
    /** Only correlated native callback can classify cancellation; host loss/timeout is uncertain. */
    fun observe(t:CheckoutTicket,now:Long,outcome:CheckoutOutcome,resolvedTransaction:String?=null,verifiedResolution:(()->Boolean)?=null):CheckoutTicket {
        val before=t.state in setOf("prepared","presentationAuthorized"); val after=t.state in setOf("mayHaveSubmitted","pending","submissionUnknown")
        return when(outcome) {
            CheckoutOutcome.localAbandon -> { requireValid(before); change(t,now,"failedBeforeSubmission",false) }
            CheckoutOutcome.storeCancelled -> { requireValid(t.state=="mayHaveSubmitted"); change(t,now,"cancelledConfirmed",true) }
            CheckoutOutcome.pending -> { requireValid(after); change(t,now,"pending",true) }
            CheckoutOutcome.uncertain -> { requireValid(after); change(t,now,"submissionUnknown",true) }
            CheckoutOutcome.verifiedResolved -> {
                requireValid(after && resolvedTransaction!=null && valid(resolvedTransaction) && verifiedResolution!=null)
                change(t,now,"resolved",true,validate={
                    val ref=db.rows("SELECT t.evidence_ref FROM transactions t JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id JOIN store_products p ON p.id=i.store_product_id AND p.context_id=i.context_id WHERE t.context_id=? AND t.id=? AND t.purchase_state='purchased' AND t.verification_state IN ('locallyVerified','serverVerified') AND p.definition_id=? AND p.config_id=? AND t.evidence_ref IS NOT NULL LIMIT 1",arrayOf(t.context,resolvedTransaction!!,t.product,t.config),1).firstOrNull()?.get(0)
                    if(ref==null) false else { EvidenceReference.parse(ref); verifiedResolution!!() }
                },resolution=resolvedTransaction)
            }
        }
    }
    fun recoverExpired(t:CheckoutTicket,now:Long):CheckoutTicket {
        requireValid(now>=t.deadline)
        return when(t.state) {
            "prepared","presentationAuthorized" -> observe(t,now,CheckoutOutcome.localAbandon)
            "mayHaveSubmitted" -> observe(t,now,CheckoutOutcome.uncertain)
            else -> read(t.context,t.id)
        }
    }
}
