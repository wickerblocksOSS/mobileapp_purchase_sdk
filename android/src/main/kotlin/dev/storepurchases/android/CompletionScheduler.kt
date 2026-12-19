package dev.storepurchases.android

import java.util.UUID
internal data class SettlementOrigin(val context:String,val transaction:String,val provider:String,val evidenceRef:String,val action:String,val sourceRevision:Long)
internal data class CompletionLease(val job:String,val owner:String,val origin:SettlementOrigin,val epoch:Long,val until:Long)
internal enum class SettlementOutcome { confirmed, definitelyNotSubmitted, uncertain }
internal data class SettlementPolicy(val maxAttempts:Long,val leaseMs:Long,val retryMs:Long)
/** Native executor seam only; no store/network calls or automatic retries. */
internal class CompletionScheduler(private val db:SQLiteStorage,private val revalidate:(SettlementOrigin)->Boolean) {
    private fun check(ok:Boolean) { if(!ok) throw StorageException(StorageFault.constraint) }
    private fun n(v:String?)=v?.toLongOrNull()?.takeIf{it in 0..9_007_199_254_740_991L} ?: throw StorageException(StorageFault.corrupt)
    private fun time(now:Long,p:SettlementPolicy)=check(now in 0..9_007_199_254_740_991L && p.maxAttempts in 1..32 && p.leaseMs in 1..300_000 && p.retryMs in 1..86_400_000)
    private fun origin(context:String,tx:String,action:String):SettlementOrigin {
        val r=db.rows("SELECT provider,evidence_ref,source_revision,purchase_state,verification_state FROM transactions WHERE context_id=? AND id=?",arrayOf(context,tx),1).firstOrNull() ?: throw StorageException(StorageFault.constraint)
        val provider=r[0] ?: throw StorageException(StorageFault.corrupt); val ref=r[1] ?: throw StorageException(StorageFault.constraint)
        check(r[3]=="purchased" && r[4] in setOf("locallyVerified","serverVerified")); EvidenceReference.parse(ref)
        val items=db.rows("SELECT i.id,i.verified_kind,p.kind,p.delivery_policy FROM transaction_items i LEFT JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id LEFT JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id WHERE i.context_id=? AND i.transaction_id=?",arrayOf(context,tx),128)
        check(items.isNotEmpty())
        for(item in items) {
            val id=item[0] ?: throw StorageException(StorageFault.corrupt); val kind=item[1] ?: throw StorageException(StorageFault.corrupt)
            check(kind==item[2] && kind !in setOf("unknown","platformExtension","rental") && item[3] in setOf("sdkManaged","applicationConfirmed","backendConfirmed") && !(kind=="consumable" && item[3]=="sdkManaged"))
            check(db.rows("SELECT 1 FROM transaction_items i JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_entitlements m ON m.product_definition_id=s.definition_id AND m.config_id=s.config_id AND m.context_id=s.context_id JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id AND e.config_id=m.config_id AND e.context_id=m.context_id WHERE i.id=? AND i.context_id=? AND NOT EXISTS (SELECT 1 FROM delivery_records d WHERE d.context_id=i.context_id AND d.item_id=i.id AND d.benefit_key=e.entitlement_key AND d.mapping_version=m.rule_version AND d.state='confirmed' AND d.quantity=i.quantity) LIMIT 1",arrayOf(id,context),1).isEmpty())
            if(kind=="consumable") check(db.rows("SELECT id FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='consumableUnits' AND state='confirmed' AND confirmation_ref IS NOT NULL",arrayOf(context,id),1).size==1)
            check(db.rows("SELECT 1 FROM subscription_observations WHERE context_id=? AND item_id=? AND status='revoked' LIMIT 1",arrayOf(context,id),1).isEmpty())
            check(db.rows("SELECT stop_settlement FROM adjustment_observations WHERE context_id=? AND item_id=? ORDER BY source_version DESC LIMIT 1",arrayOf(context,id),1).firstOrNull()?.get(0)!="1")
            val deliveries=db.rows("SELECT d.state,d.benefit_key,d.quantity,i.quantity,d.confirmed_at FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id WHERE d.context_id=? AND d.item_id=?",arrayOf(context,id),128)
            check(deliveries.isNotEmpty() && deliveries.all{it[0]=="confirmed" && it[1]!="pendingPolicy" && it[2]==it[3] && it[4]!=null})
        }
        val consumables=items.count{it[1]=="consumable"}
        check(if(provider=="apple") action=="finish" else provider=="google" && (if(consumables==items.size) action=="consume" else consumables==0 && action=="acknowledge"))
        val o=SettlementOrigin(context,tx,provider,ref,action,n(r[2])); check(revalidate(o)); return o
    }
    private fun job(context:String,id:String)=db.rows("SELECT transaction_id,action,state,owner,lease_epoch,lease_until,attempts,next_attempt_at,deadline_at,last_error FROM completion_jobs WHERE context_id=? AND id=?",arrayOf(context,id),1).firstOrNull() ?: throw StorageException(StorageFault.constraint)
    private fun notify(context:String,id:String,tx:String,state:String,now:Long,rev:Long) {
        db.execute("UPDATE transactions SET completion_state=? WHERE context_id=? AND id=?",arrayOf(state,context,tx))
        db.execute("INSERT INTO event_outbox VALUES(?,?,?,'completionChanged',?,?,?)",arrayOf(rev.toString(),UUID.randomUUID().toString(),context,id,"{\"state\":\"$state\"}",now.toString()))
    }
    private fun set(context:String,id:String,tx:String,state:String,now:Long,rev:Long,error:String?=null,next:Long?=null) {
        db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,last_error=?,next_attempt_at=COALESCE(?,next_attempt_at) WHERE context_id=? AND id=?",arrayOf(state,error,next?.toString(),context,id)); notify(context,id,tx,state,now,rev)
    }
    private class Existing(val id:String):RuntimeException()
    private class NoWork:RuntimeException()
    fun request(context:String,transaction:String,action:String,now:Long,deadline:Long?):String {
        var id=""
        try { LedgerRepository(db).write { rev ->
            id = enqueueInWrite(context,transaction,action,now,deadline,rev)
        } } catch(e:Existing) { return e.id }
        return id
    }
    // Caller owns the ledger write and its outbox revision.
    fun enqueueInWrite(context:String,transaction:String,action:String,now:Long,deadline:Long?,rev:Long):String {
        check(now in 0..9_007_199_254_740_991L && (deadline==null || deadline in now..9_007_199_254_740_991L))
        var id=""
        db.rows("SELECT id,action FROM completion_jobs WHERE transaction_id=? AND context_id=?",arrayOf(transaction,context),1).firstOrNull()?.let{ check(it[1]==action); throw Existing(it[0]!!) }
        check(db.rows("SELECT id FROM transactions WHERE context_id=? AND id=? AND completion_state='notEligible'",arrayOf(context,transaction),1).size==1)
        origin(context,transaction,action); id=UUID.randomUUID().toString()
        db.execute("INSERT INTO completion_jobs(id,context_id,transaction_id,action,state,next_attempt_at,deadline_at) VALUES(?,?,?,?,'ready',?,?)",arrayOf(id,context,transaction,action,now.toString(),deadline?.toString())); notify(context,id,transaction,"ready",now,rev)
        return id
    }
    fun claim(context:String,id:String,owner:String,now:Long,policy:SettlementPolicy):CompletionLease? {
        time(now,policy); check(owner.isNotEmpty() && owner.toByteArray(Charsets.UTF_8).size<=128 && '\u0000' !in owner)
        var lease:CompletionLease?=null
        try { LedgerRepository(db).write { rev ->
            val r=job(context,id); val tx=r[0]!!; val action=r[1]!!
            if(r[2]=="inFlight") { if(now>=n(r[5])) {set(context,id,tx,"uncertain",now,rev,"leaseExpired"); return@write}; throw NoWork() }
            if(r[2] !in setOf("ready","retryableFailure")) throw NoWork()
            val attempts=n(r[6]); val epoch=n(r[4]); check(epoch<9_007_199_254_740_991L)
            if(r[8]!=null && now>=n(r[8])) {set(context,id,tx,"deadlineAtRisk",now,rev,"deadlineReached"); return@write}
            if(now<n(r[7])) throw NoWork()
            if(attempts>=policy.maxAttempts) {set(context,id,tx,"blocked",now,rev,"retryExhausted"); return@write}
            val o=origin(context,tx,action); val until=minOf(now+policy.leaseMs,r[8]?.let{n(it)} ?: 9_007_199_254_740_991L)
            check(until<=9_007_199_254_740_991L)
            db.execute("UPDATE completion_jobs SET state='inFlight',owner=?,lease_epoch=lease_epoch+1,lease_until=?,attempts=attempts+1,last_error=NULL WHERE context_id=? AND id=?",arrayOf(owner,until.toString(),context,id)); notify(context,id,tx,"inFlight",now,rev); lease=CompletionLease(id,owner,o,epoch+1,until)
        } } catch(_:NoWork) {return null}
        return lease
    }
    private fun live(l:CompletionLease,now:Long):List<String?> {
        val r=job(l.origin.context,l.job)
        check(now>=0 && r[0]==l.origin.transaction && r[1]==l.origin.action && r[2]=="inFlight" && r[3]==l.owner && n(r[4])==l.epoch && n(r[5])==l.until && now<l.until)
        check(origin(l.origin.context,l.origin.transaction,l.origin.action)==l.origin); return r
    }
    fun validateForDispatch(l:CompletionLease,now:Long)=db.transaction {
        val r=live(l,now); check(r[9]==null)
        db.execute("UPDATE completion_jobs SET last_error='dispatchReserved' WHERE context_id=? AND id=?",arrayOf(l.origin.context,l.job))
    }
    fun due(context:String,now:Long,limit:Int=32):List<String> {
        check(now>=0 && limit in 1..100)
        return db.rows("SELECT id FROM completion_jobs WHERE context_id=? AND ((state IN ('ready','retryableFailure') AND (next_attempt_at<=? OR deadline_at<=?)) OR (state='inFlight' AND lease_until<=?)) ORDER BY CASE WHEN deadline_at IS NULL THEN 1 ELSE 0 END,deadline_at,next_attempt_at,id LIMIT ?",arrayOf(context,now.toString(),now.toString(),now.toString(),limit.toString()),limit).map{it[0]!!}
    }
    fun finish(l:CompletionLease,now:Long,outcome:SettlementOutcome,policy:SettlementPolicy) {
        time(now,policy)
        LedgerRepository(db).write { rev ->
            val r=live(l,now); val o=l.origin
            when(outcome) {
                SettlementOutcome.confirmed -> { check(r[9]=="dispatchReserved"); set(o.context,l.job,o.transaction,"completed",now,rev) }
                SettlementOutcome.uncertain -> set(o.context,l.job,o.transaction,"uncertain",now,rev,"submissionUnknown")
                SettlementOutcome.definitelyNotSubmitted -> if(n(r[6])>=policy.maxAttempts) set(o.context,l.job,o.transaction,"blocked",now,rev,"retryExhausted") else {
                    val next=now+policy.retryMs; check(next<=9_007_199_254_740_991L)
                    if(r[8]!=null && next>=n(r[8])) set(o.context,l.job,o.transaction,"deadlineAtRisk",now,rev,"deadlineAtRisk") else set(o.context,l.job,o.transaction,"retryableFailure",now,rev,"notSubmitted",next)
                }
            }
        }
    }
    /** Expire a lease even when evidence is inaccessible, never steal a live flight. */
    fun recoverExpired(context:String,id:String,now:Long) {
        try { LedgerRepository(db).write { rev ->
            val r=job(context,id)
            if(r[1]!="acknowledge" || r[2]!="inFlight" || now<n(r[5])) throw NoWork()
            set(context,id,r[0]!!,"uncertain",now,rev,"leaseExpired")
        } } catch(_:NoWork) { }
    }
    fun recoveryIssue(context:String,id:String,now:Long,reason:String,exhausted:Boolean) {
        check(reason in setOf("configurationUnavailable","evidenceUnavailable","ownershipUnavailable","ownershipUnconfirmed","retryExhausted","deadlineReached"))
        try { LedgerRepository(db).write { rev ->
            val r=job(context,id)
            if(r[1]!="acknowledge" || r[2] !in setOf("ready","retryableFailure","uncertain","deadlineAtRisk","blocked")) throw NoWork()
            val deadlineRisk=reason=="deadlineReached" || (r[8]!=null && now>=n(r[8]))
            val state=if(deadlineRisk && r[2]!="uncertain") "deadlineAtRisk" else if(exhausted && r[2] in setOf("ready","retryableFailure")) "blocked" else r[2]!!
            val error=if(deadlineRisk) "deadlineReached" else reason
            if(state==r[2] && error==r[9]) throw NoWork()
            set(context,id,r[0]!!,state,now,rev,error)
        } } catch(_:NoWork) { }
    }
    fun reconcileCompleted(context:String,id:String,now:Long,confirmed:(SettlementOrigin)->Boolean) {
        check(now in 0..9_007_199_254_740_991L)
        LedgerRepository(db).write { rev ->
            val r=job(context,id); val tx=r[0]!!; val action=r[1]!!; check(r[2] in setOf("uncertain","deadlineAtRisk","blocked","ready","retryableFailure")); val o=origin(context,tx,action); check(confirmed(o)); set(context,id,tx,"completed",now,rev)
        }
    }
}
