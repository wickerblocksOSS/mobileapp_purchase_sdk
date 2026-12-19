package dev.storepurchases.android

import java.util.UUID

private const val scopeSQL = """
SELECT id FROM contexts WHERE id=? AND app_id=? AND provider=? AND environment=? AND subject_ref=? AND config_hash=? AND epoch=?
"""
private const val workSQL = """
SELECT t.id FROM transactions t JOIN transaction_items i ON i.context_id=t.context_id AND i.transaction_id=t.id
JOIN delivery_records d ON d.item_id=i.id AND d.context_id=i.context_id
WHERE t.context_id=? AND t.id>? AND t.completion_state='notEligible' AND t.purchase_state='purchased'
AND t.verification_state='locallyVerified' AND i.verified_kind='nonConsumable' AND d.state='unknown' AND d.benefit_key='pendingPolicy'
ORDER BY t.id LIMIT ?
"""
private const val originSQL = """
SELECT i.id,p.delivery_policy,t.evidence_ref,t.source_revision,t.purchased_at,p.id,s.config_id,t.observed_at,COALESCE((SELECT trusted_at FROM entitlement_clock WHERE context_id=t.context_id),0)
FROM transactions t JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id
JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id AND s.provider=t.provider
JOIN config_revisions c ON c.id=s.config_id AND c.context_id=s.context_id
JOIN product_definitions p ON p.id=s.definition_id AND p.config_id=s.config_id AND p.context_id=s.context_id
WHERE t.context_id=? AND t.id=? AND c.hash=? AND t.app_id=? AND t.provider=? AND t.environment=?
AND t.purchase_state='purchased' AND t.verification_state='locallyVerified' AND t.completion_state='notEligible'
AND i.quantity=1 AND i.verified_kind='nonConsumable' AND p.kind=i.verified_kind AND i.effective_until IS NULL
AND (i.effective_from IS NULL OR i.effective_from=t.purchased_at) AND p.delivery_policy IN ('sdkManaged','applicationConfirmed')
AND (SELECT count(*) FROM transaction_items WHERE transaction_id=t.id)=1
AND NOT EXISTS (SELECT 1 FROM adjustment_observations WHERE item_id=i.id)
"""
private const val mapSQL = """
SELECT e.entitlement_key,m.rule_version,m.rule_json,e.aggregation_policy
FROM product_entitlements m JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id
AND e.config_id=m.config_id AND e.context_id=m.context_id
WHERE m.context_id=? AND m.config_id=? AND m.product_definition_id=? ORDER BY e.entitlement_key LIMIT 129
"""
private const val markerSQL = """
SELECT id FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='pendingPolicy' AND state='unknown' AND quantity=1
"""
private const val removeSQL = """
DELETE FROM delivery_records WHERE context_id=? AND id=? AND state='unknown'
"""
private const val startSQL = """
UPDATE transaction_items SET effective_from=? WHERE context_id=? AND id=? AND effective_from IS NULL
"""
private const val insertSQL = """
INSERT INTO delivery_records(id,context_id,item_id,benefit_key,quantity,state,idempotency_key,mapping_version,created_at,confirmed_at)
VALUES(?,?,?,?,1,?,?,?,?,?)
"""
private const val eventSQL = """
INSERT INTO event_outbox VALUES(?,?,?,?,?,'{}',?)
"""
private const val pendingSQL = """
SELECT d.id,d.idempotency_key,d.benefit_key,i.transaction_id FROM delivery_records d
JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
WHERE d.context_id=? AND d.state='awaiting' AND i.verified_kind='nonConsumable' AND t.purchase_state='purchased'
AND t.verification_state='locallyVerified' AND t.completion_state='notEligible' AND d.id>? ORDER BY d.id LIMIT ?
"""
private const val receiptSQL = """
SELECT i.transaction_id,d.state,d.confirmation_ref,d.item_id FROM delivery_records d
JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
WHERE d.context_id=? AND d.id=? AND d.idempotency_key=? AND i.verified_kind='nonConsumable'
"""
private const val confirmSQL = """
UPDATE delivery_records SET state='confirmed',confirmed_at=?,confirmation_ref=? WHERE context_id=? AND id=? AND state='awaiting'
"""
private const val allSQL = """
SELECT id,state,benefit_key,mapping_version FROM delivery_records WHERE context_id=? AND item_id=? ORDER BY benefit_key LIMIT 129
"""

internal data class PermanentDelivery(val id:String, val key:String, val benefit:String,
                                      val transaction:String, val revision:Long)

/** Executor-confined. Only the trusted native resolver supplies scope, current
 * proof validation and the store deadline. No wire values authorize work. */
internal class LedgerPipeline(private val db:SQLiteStorage, private val scope:ObservedHistoryScope,
    mode:String, private val policy:GrantPolicy, private val deadline:(SettlementOrigin)->Long,
    private val verify:(SettlementOrigin)->Boolean) {
    private val context = scope.context
    private val repo = LedgerRepository(db)
    private val queue = CompletionScheduler(db,verify)
    private val engine = EntitlementEngine(db) { o ->
        verify(SettlementOrigin(o.context,o.transaction,"google",o.evidenceRef,"acknowledge",o.sourceVersion))
    }
    private fun check(ok:Boolean) { if (!ok) throw StorageException(StorageFault.constraint) }
    init { check(mode=="local" && scope.provider=="google" && policy.namedMappings) }

    fun observer(clock:()->GrantTime):(String)->Unit = { tx -> advance(tx,clock()) }

    private fun active() {
        check(scope.epoch>0 && db.rows(scopeSQL,arrayOf(context,scope.app,scope.provider,scope.environment,
            scope.subject,scope.config,scope.epoch.toString()),1).size==1)
    }
    fun entitlement(key:String,time:GrantTime):GrantRead {
        active()
        return engine.refresh(context,key,policy,time)
    }
    fun ownership(product:String,time:GrantTime):GrantValue {
        active()
        return engine.productOwnership(context,product,policy,time)
    }
    fun snapshot():LedgerSnapshot {
        active()
        return EventRepository(db).snapshot(context)
    }
    fun replay(cursor:ReplayCursor,limit:Int):ReplayPage {
        active()
        return EventRepository(db).replay(context,cursor,limit)
    }
    fun history(limit:Int,cursor:ObservedHistoryCursor?=null) = ObservedHistory(db).read(scope,limit,cursor)

    private data class Plan(val item:String,val managed:Boolean,val start:String,
                            val benefits:List<Pair<String,String>>,val origin:SettlementOrigin)
    private fun plan(tx:String,time:GrantTime):Plan {
        val r=db.rows(originSQL,arrayOf(context,tx,scope.config,scope.app,scope.provider,scope.environment),1)
            .singleOrNull() ?: throw StorageException(StorageFault.constraint)
        val origin=SettlementOrigin(context,tx,"google",r[2] ?: throw StorageException(StorageFault.constraint),
            "acknowledge",r[3]?.toLongOrNull() ?: throw StorageException(StorageFault.corrupt))
        val observed=r[7]?.toLongOrNull() ?: throw StorageException(StorageFault.corrupt)
        val high=r[8]?.toLongOrNull() ?: throw StorageException(StorageFault.corrupt)
        val purchase=r[4]?.toLongOrNull() ?: throw StorageException(StorageFault.corrupt)
        check(time.trusted && purchase in 0..observed && time.now in observed..9_007_199_254_740_991L &&
            time.now>=high && policy.maxAgeMs>0 &&
            (policy.mode==GrantOfflinePolicy.preserveVerifiedPerpetual || time.now-observed<policy.maxAgeMs))
        check(verify(origin))
        val rows=db.rows(mapSQL,arrayOf(context,r[6]!!,r[5]!!),129)
        check(rows.size in 1..128)
        val benefits=rows.map { row ->
            check(!row[0].isNullOrEmpty() && row[0]!="pendingPolicy" && row[2]=="{}" && row[3]=="any")
            row[0]!! to row[1]!!
        }
        return Plan(r[0]!!,r[1]=="sdkManaged",r[4]!!,benefits,origin)
    }
    private fun uuid()=UUID.randomUUID().toString()
    private fun emit(id:String,type:String,rev:Long,now:Long) {
        db.execute(eventSQL,arrayOf(rev.toString(),uuid(),context,type,id,now.toString()))
    }

    // The verified observation survives a rollback of the downstream write.
    fun advance(tx:String,time:GrantTime) {
        active()
        check(time.trusted && time.now in 0..9_007_199_254_740_991L)
        if(db.rows("SELECT 1 FROM transaction_items i JOIN delivery_records d ON d.item_id=i.id JOIN transactions t ON t.id=i.transaction_id WHERE i.context_id=? AND i.transaction_id=? AND i.verified_kind='nonConsumable' AND d.state='unknown' AND d.benefit_key='pendingPolicy' AND t.purchase_state='purchased' AND t.completion_state='notEligible'",arrayOf(context,tx),1).isEmpty()) return
        repo.write { rev ->
            val p=plan(tx,time)
            val marker=db.rows(markerSQL,arrayOf(context,p.item),1).singleOrNull()?.get(0)
                ?: throw StorageException(StorageFault.constraint)
            // v8 receipts ingested before dev.51 can lack the effective date.
            db.execute(startSQL,arrayOf(p.start,context,p.item))
            db.execute(removeSQL,arrayOf(context,marker))
            val now=time.now.toString()
            for ((key,version) in p.benefits) {
                val id=uuid()
                val token=(uuid()+uuid()).replace("-","")
                db.execute(insertSQL,arrayOf(id,context,p.item,key,if(p.managed) "confirmed" else "awaiting",
                    token,version,now,if(p.managed) now else null))
                emit(id,if(p.managed) "deliveryChanged" else "deliveryRequested",rev,time.now)
            }
            project(tx,p,time,rev)
        }
    }
    private fun project(tx:String,p:Plan,time:GrantTime,rev:Long) {
        val rows=db.rows(allSQL,arrayOf(context,p.item),129)
        check(rows.size==p.benefits.size)
        for ((r,b) in rows.zip(p.benefits)) {
            check(r[2]==b.first && r[3]==b.second && r[1] in setOf("confirmed","awaiting"))
        }
        if(rows.any { it[1]!="confirmed" }) return
        for (r in rows) engine.projectInWrite(context,r[0]!!,policy,time,rev)
        queue.enqueueInWrite(context,tx,"acknowledge",time.now,deadline(p.origin),rev)
    }
    fun pending(limit:Int,time:GrantTime,after:String=""):List<PermanentDelivery> {
        active()
        check(limit in 1..100)
        val revision=repo.currentRevision()
        return db.rows(pendingSQL,arrayOf(context,after,limit.toString()),limit).map { r ->
            val tx=r[3]!!
            check(!plan(tx,time).managed)
            PermanentDelivery(r[0]!!,r[1]!!,r[2]!!,tx,revision)
        }
    }
    fun confirm(delivery:PermanentDelivery,receipt:String,time:GrantTime) {
        active()
        check(time.trusted && time.now in 0..9_007_199_254_740_991L &&
            receipt.toByteArray().size in 1..128 && '\u0000' !in receipt)
        val r=db.rows(receiptSQL,arrayOf(context,delivery.id,delivery.key),1).singleOrNull()
            ?: throw StorageException(StorageFault.constraint)
        val tx=delivery.transaction
        check(r[0]==tx)
        if(r[1]=="confirmed" && r[2]==receipt) return
        repo.write { rev ->
            val p=plan(tx,time)
            check(!p.managed && p.item==r[3] && r[1]=="awaiting" && delivery.revision==rev-1)
            db.execute(confirmSQL,arrayOf(time.now.toString(),receipt,context,delivery.id))
            emit(delivery.id,"deliveryChanged",rev,time.now)
            project(tx,p,time,rev)
        }
    }
    fun recover(limit:Int,time:GrantTime,after:String=""):List<String> {
        active()
        check(limit in 1..100)
        val ids=db.rows(workSQL,arrayOf(context,after,limit.toString()),limit).map { it[0]!! }
        for(id in ids) advance(id,time)
        return ids
    }
}
