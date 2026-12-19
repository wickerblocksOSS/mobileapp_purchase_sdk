package dev.storepurchases.android

import java.util.UUID

// Internal trusted seam. Verify the entire scoped authoritative fact, never a notification hint.
internal data class AdjustmentFact(val item:String,val event:String,val proof:String,val reason:String,val version:Long,val refunded:Long?,val verifiedAt:Long,val effectiveAt:Long,val stopSettlement:Boolean)
internal data class AdjustmentIntent(val id:String,val item:String,val key:String,val reason:String,val state:String,val delta:Long,val refunded:Long,val version:Long)
internal sealed class AdjustmentResult { data class Recorded(val intent:AdjustmentIntent):AdjustmentResult(); object Unchanged:AdjustmentResult(); object Requery:AdjustmentResult() }
internal class PurchaseAdjustments(val db:SQLiteStorage,val context:String,val subject:String,private val verify:(AdjustmentFact,String,String,String)->Boolean) {
    private fun check(ok:Boolean) {if(!ok) throw StorageException(StorageFault.constraint)}
    private fun digest(s:String)=s.matches(Regex("[0-9a-f]{64}"))
    private class NoChange(val result:AdjustmentResult):Exception()
    private val select="SELECT a.id,a.item_id,a.idempotency_key,a.reason,CASE WHEN c.adjustment_id IS NOT NULL THEN 'confirmed' ELSE a.state END,a.quantity_delta,o.refunded_quantity,o.source_version,a.source_event_key,o.proof_digest,o.verified_at,a.effective_at,o.stop_settlement,c.confirmation_digest FROM adjustment_records a JOIN adjustment_observations o ON o.context_id=a.context_id AND o.adjustment_id=a.id JOIN contexts x ON x.id=a.context_id LEFT JOIN adjustment_confirmations c ON c.context_id=a.context_id AND c.adjustment_id=a.id WHERE a.context_id=? AND x.subject_ref=?"
    private val args get()=arrayOf(context,subject)
    private fun intent(r:List<String?>)=AdjustmentIntent(r[0]!!,r[1]!!,r[2]!!,r[3]!!,r[4]!!,r[5]!!.toLong(),r[6]!!.toLong(),r[7]!!.toLong())
    fun history(after:String="",limit:Int=32):List<AdjustmentIntent> {check(limit in 1..100);return db.rows(select+" AND a.id>? ORDER BY a.id LIMIT ?",args+arrayOf(after,limit.toString()),limit).map(::intent)}
    fun pending(limit:Int=32):List<AdjustmentIntent> {check(limit in 1..100);return db.rows(select+" AND o.host_required=1 AND c.adjustment_id IS NULL AND NOT EXISTS(SELECT 1 FROM adjustment_observations p WHERE p.context_id=o.context_id AND p.item_id=o.item_id AND p.source_version<o.source_version AND p.host_required=1 AND NOT EXISTS(SELECT 1 FROM adjustment_confirmations c2 WHERE c2.context_id=p.context_id AND c2.adjustment_id=p.adjustment_id)) ORDER BY o.revision,a.id LIMIT ?",args+limit.toString(),limit).map(::intent)}
    fun record(f:AdjustmentFact,now:Long,reproject:(String,Long)->Unit):AdjustmentResult {
        check(digest(f.event)&&digest(f.proof)&&f.version>=0&&f.effectiveAt>=0&&f.effectiveAt<=f.verifiedAt&&f.verifiedAt<=now&&now<=9_007_199_254_740_991L&&f.reason in setOf("refund","revocation","reversal"))
        var result:AdjustmentResult=AdjustmentResult.Unchanged
        try { LedgerRepository(db).write { rev ->
            val r=db.rows("SELECT i.quantity,i.verified_kind,t.id,t.provider,t.store_identity_digest,t.verification_state,t.purchase_state FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN contexts c ON c.id=i.context_id WHERE i.context_id=? AND c.subject_ref=? AND i.id=?",args+f.item,1).firstOrNull()?:throw StorageException(StorageFault.constraint)
            val qty=r[0]!!.toLong();val kind=r[1]!!;val tx=r[2]!!
            check(qty in 1L..2147483647L && r[5] in setOf("locallyVerified","serverVerified") && r[6] in setOf("purchased","refunded","revoked","expired"))
            check(verify(f,context,r[3]!!,r[4]!!));val q=f.refunded?:throw NoChange(AdjustmentResult.Requery)
            check(q in 0L..qty && (q<qty||f.stopSettlement) && (kind=="consumable"||qty==1L) && kind !in setOf("unknown","platformExtension"))
            val stop=if(f.stopSettlement) "1" else "0"
            db.rows(select+" AND a.item_id=? AND a.source_event_key=?",args+arrayOf(f.item,f.event),1).firstOrNull()?.let{old->
                check(old[3]==f.reason&&old[6]==q.toString()&&old[7]==f.version.toString()&&old[9]==f.proof&&old[10]==f.verifiedAt.toString()&&old[11]==f.effectiveAt.toString()&&old[12]==stop);throw NoChange(AdjustmentResult.Recorded(intent(old)))
            }
            val prior=db.rows(select+" AND a.item_id=? ORDER BY o.source_version DESC LIMIT 1",args+f.item,1).firstOrNull();val before=prior?.get(6)?.toLong()?:0L
            val fields=arrayOf(f.version.toString(),f.event,f.proof,f.verifiedAt.toString(),f.effectiveAt.toString(),f.reason,q.toString(),stop)
            val watermark=db.rows("SELECT source_version,event_digest,proof_digest,verified_at,effective_at,reason,refunded_quantity,stop_settlement FROM adjustment_watermarks WHERE context_id=? AND item_id=?",arrayOf(context,f.item),1).firstOrNull()
            if(watermark!=null){if(watermark[0]==fields[0]){check(watermark==fields.toList());throw NoChange(AdjustmentResult.Unchanged)};check(f.version>watermark[0]!!.toLong()&&f.verifiedAt>=watermark[3]!!.toLong()&&f.effectiveAt>=watermark[4]!!.toLong()&&watermark[1]!=f.event)}
            db.execute("INSERT INTO adjustment_watermarks VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(context_id,item_id) DO UPDATE SET source_version=excluded.source_version,event_digest=excluded.event_digest,proof_digest=excluded.proof_digest,verified_at=excluded.verified_at,effective_at=excluded.effective_at,reason=excluded.reason,refunded_quantity=excluded.refunded_quantity,stop_settlement=excluded.stop_settlement",arrayOf(context,f.item)+fields)
            if(q==before){check((prior?.get(12)?:"0")==stop);return@write}
            check(if(q<before) f.reason=="reversal" else f.reason!="reversal")
            val delivery=db.rows("SELECT state,quantity,confirmation_ref FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='consumableUnits'",arrayOf(context,f.item),1).firstOrNull()
            val host=kind=="consumable"&&delivery?.get(0)=="confirmed"&&delivery[1]==qty.toString()&&delivery[2]!=null
            val id=UUID.randomUUID().toString();val key=(UUID.randomUUID().toString()+UUID.randomUUID().toString()).replace("-","")
            val state=if(host) "awaiting" else "unknown"
            db.execute("INSERT INTO adjustment_records VALUES(?,?,?,?,?,?,?,?,?)",arrayOf(id,context,f.item,f.event,(before-q).toString(),f.reason,state,key,f.effectiveAt.toString()))
            db.execute("INSERT INTO adjustment_observations VALUES(?,?,?,?,?,?,?,?,?,?)",arrayOf(context,id,f.item,f.version.toString(),q.toString(),f.proof,f.verifiedAt.toString(),stop,if(host) "1" else "0",rev.toString()))
            if(f.stopSettlement) db.rows("SELECT id,state,last_error FROM completion_jobs WHERE context_id=? AND transaction_id=? AND state NOT IN ('completed','blocked','uncertain')",arrayOf(context,tx),2).forEach{j->
                val st=if(j[1]=="inFlight"&&j[2]=="dispatchReserved") "uncertain" else "blocked"
                db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,last_error='verifiedAdjustment' WHERE context_id=? AND id=?",arrayOf(st,context,j[0]))
                db.execute("UPDATE transactions SET completion_state=? WHERE context_id=? AND id=?",arrayOf(st,context,tx));emit("completionChanged",j[0]!!,st,now,rev)
            }
            emit(if(host) "adjustmentRequested" else "adjustmentChanged",id,state,now,rev);reproject(f.item,rev);result=AdjustmentResult.Recorded(intent(db.rows(select+" AND a.id=?",args+id,1).single()))
        }} catch(e:NoChange){return e.result};return result
    }
    private fun emit(type:String,id:String,state:String,now:Long,rev:Long){db.execute("INSERT INTO event_outbox VALUES(?,?,?,?,?,?,?)",arrayOf(rev.toString(),UUID.randomUUID().toString(),context,type,id,"{\"state\":\"$state\"}",now.toString()))}
    fun confirm(id:String,key:String,delta:Long,confirmationDigest:String,now:Long):AdjustmentIntent {
        check(digest(confirmationDigest)&&now in 0..9_007_199_254_740_991L);var result:AdjustmentIntent?=null
        try {LedgerRepository(db).write { rev ->
            val r=db.rows(select+" AND a.id=?",args+id,1).firstOrNull()?:throw StorageException(StorageFault.constraint);val i=intent(r);check(i.key==key&&i.delta==delta)
            if(i.state=="confirmed"){check(r[13]==confirmationDigest);throw NoChange(AdjustmentResult.Recorded(i))};check(i.state=="awaiting")
            db.execute("INSERT INTO adjustment_confirmations VALUES(?,?,?,?,?)",arrayOf(context,id,confirmationDigest,now.toString(),rev.toString()));emit("adjustmentChanged",id,"confirmed",now,rev);result=intent(db.rows(select+" AND a.id=?",args+id,1).single())
        }}catch(e:NoChange){return (e.result as AdjustmentResult.Recorded).intent};return result?:throw StorageException(StorageFault.corrupt)
    }
}

internal fun EntitlementEngine.recordAdjustment(repository:PurchaseAdjustments,fact:AdjustmentFact,policy:GrantPolicy,time:GrantTime):AdjustmentResult {
    if(!time.trusted) throw StorageException(StorageFault.constraint)
    return repository.record(fact,time.now){item,rev->reprojectAdjustedItem(repository.db,repository.context,item,policy,time,rev)}
}
