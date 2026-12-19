package dev.storepurchases.android

import java.util.UUID

internal data class ConsumableScope(val context:String,val subject:String,val config:String)
internal data class ConsumableIntent(val id:String,val key:String,val item:String,val transaction:String,val quantity:Long,val state:String,val confirmedUnits:Long=0)
/** Trusted native seam only. Host atomically persists benefit and idempotency key before confirm.
 * authorizeNew must prove fresh checkout or authoritative not-yet-delivered history. No SDK wallet. */
internal class ConsumableDelivery(private val db:SQLiteStorage,private val scope:ConsumableScope,
    private val verify:(ConsumableIntent,String,Long)->Boolean) {
    private val select = "SELECT d.id,d.idempotency_key,d.quantity,d.state,d.confirmation_ref,i.id,t.id,t.evidence_ref,t.source_revision,t.purchase_state,t.verification_state,t.completion_state,i.quantity FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id JOIN contexts c ON c.id=d.context_id JOIN config_revisions f ON f.id=s.config_id AND f.context_id=c.id AND f.hash=c.config_hash WHERE d.context_id=? AND c.subject_ref=? AND s.config_id=? AND i.verified_kind='consumable' AND p.kind='consumable' AND p.delivery_policy IN ('applicationConfirmed','backendConfirmed') AND s.provider=t.provider AND NOT EXISTS (SELECT 1 FROM product_entitlements m WHERE m.context_id=p.context_id AND m.config_id=p.config_id AND m.product_definition_id=p.id)"
    private val args get()=arrayOf(scope.context,scope.subject,scope.config)
    private class Unchanged(val intent:ConsumableIntent):Exception()
    private fun check(ok:Boolean) {if(!ok) throw StorageException(StorageFault.constraint)}
    private fun row(id:String)=db.rows(select+" AND d.id=?",args+id,1).firstOrNull()?:throw StorageException(StorageFault.constraint)
    private fun intent(r:List<String?>):ConsumableIntent {
        val q=r[2]?.toLongOrNull()?:throw StorageException(StorageFault.constraint)
        check(q in 1L..2147483647L && r[2]==r[12])
        val delivered=when {
            r[3]=="confirmed" -> q
            r[3]=="awaiting" && r[4]!=null -> {
                val marker=Regex("partial:([1-9][0-9]{0,9}):[a-f0-9]{64}").matchEntire(r[4]!!)
                    ?:throw StorageException(StorageFault.corrupt)
                marker.groupValues[1].toLong().also { check(it<q) }
            }
            else -> 0L
        }
        return ConsumableIntent(r[0]!!,r[1]!!,r[5]!!,r[6]!!,q,r[3]!!,delivered)
    }
    private fun eligible(r:List<String?>,i:ConsumableIntent) {
        val ref=r[7]?:throw StorageException(StorageFault.constraint)
        check(r[9]=="purchased" && r[10] in setOf("locallyVerified","serverVerified") && r[11]=="notEligible")
        check(db.rows("SELECT 1 FROM adjustment_observations WHERE context_id=? AND item_id=? LIMIT 1",arrayOf(scope.context,i.item),1).isEmpty());
        EvidenceReference.parse(ref);check(verify(i,ref,r[8]!!.toLong()))
    }
    private fun benefit(id:String)=db.rows("SELECT benefit_key FROM delivery_records WHERE id=?",arrayOf(id),1).single()[0]
    private fun emit(i:ConsumableIntent,state:String,now:Long,rev:Long) {
        db.execute("INSERT INTO event_outbox VALUES(?,?,?,'deliveryChanged',?,?,?)",arrayOf(rev.toString(),UUID.randomUUID().toString(),scope.context,i.id,"{\"state\":\"$state\"}",now.toString()))
    }
    fun authorize(id:String,now:Long,authorizeNew:(ConsumableIntent)->Boolean):ConsumableIntent {
        check(now>=0);var result:ConsumableIntent?=null
        try {LedgerRepository(db).write {rev ->
            val r=row(id);val i=intent(r);val b=benefit(id)
            if(b=="consumableUnits" && r[3] in setOf("awaiting","confirmed")) {if(i.state=="awaiting") eligible(r,i);throw Unchanged(i)}
            check(b=="consumableUnits" && r[3]=="unknown");eligible(r,i);check(authorizeNew(i))
            db.execute("UPDATE delivery_records SET state='awaiting' WHERE id=? AND context_id=?",arrayOf(id,scope.context));emit(i,"awaiting",now,rev);result=intent(row(id))
        }}catch(e:Unchanged){return e.intent};return result?:throw StorageException(StorageFault.corrupt)
    }
    fun pendingDeliveries(after:String="",limit:Int=32):List<ConsumableIntent> {
        check(limit in 1..100);return db.rows(select+" AND d.benefit_key='consumableUnits' AND d.state='awaiting' AND t.purchase_state='purchased' AND t.completion_state='notEligible' AND NOT EXISTS(SELECT 1 FROM adjustment_observations a WHERE a.context_id=d.context_id AND a.item_id=d.item_id) AND d.id>? ORDER BY d.id LIMIT ?",args+arrayOf(after,limit.toString()),limit).map {r->val i=intent(r);eligible(r,i);i}
    }
    // A cumulative host receipt never authorizes settlement until the final confirmation.
    fun confirmProgress(id:String,key:String,units:Long,digest:String,now:Long):ConsumableIntent {
        check(now>=0 && digest.matches(Regex("[0-9a-f]{64}")))
        var result:ConsumableIntent?=null
        try {LedgerRepository(db).write {rev ->
            val r=row(id)
            val i=intent(r)
            check(i.key==key && i.state=="awaiting" && benefit(id)=="consumableUnits")
            eligible(r,i)
            check(units in 1 until i.quantity && units>=i.confirmedUnits)
            val marker="partial:$units:$digest"
            if(units==i.confirmedUnits) { check(r[4]==marker); throw Unchanged(i) }
            db.execute("UPDATE delivery_records SET confirmation_ref=? WHERE context_id=? AND id=?",arrayOf(marker,scope.context,id))
            emit(i,"awaiting",now,rev)
            result=intent(row(id))
        }} catch(e:Unchanged){return e.intent}
        return result?:throw StorageException(StorageFault.corrupt)
    }
    fun confirmDelivery(id:String,key:String,quantity:Long,confirmationDigest:String,now:Long):ConsumableIntent {
        check(now>=0 && confirmationDigest.matches(Regex("[0-9a-f]{64}")));var result:ConsumableIntent?=null
        try {LedgerRepository(db).write {rev ->
            val r=row(id);val i=intent(r);check(i.key==key && i.quantity==quantity && benefit(id)=="consumableUnits")
            if(r[3]=="confirmed") {check(r[4]==confirmationDigest);throw Unchanged(i)}
            check(r[3]=="awaiting");eligible(r,i)
            db.execute("UPDATE delivery_records SET state='confirmed',confirmed_at=?,confirmation_ref=? WHERE id=? AND context_id=?",arrayOf(now.toString(),confirmationDigest,id,scope.context));emit(i,"confirmed",now,rev);result=intent(row(id))
        }}catch(e:Unchanged){return e.intent};return result?:throw StorageException(StorageFault.corrupt)
    }
}
