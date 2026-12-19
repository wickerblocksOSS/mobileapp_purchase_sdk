package dev.storepurchases.android

import java.util.UUID

// Internal provisional policy; all times are UTC milliseconds.
internal enum class GrantOfflinePolicy { requireFresh, preserveVerifiedPerpetual, boundedTerm }
internal data class GrantPolicy(val mode: GrantOfflinePolicy, val maxAgeMs: Long, val namedMappings: Boolean, val completeCoverage: Boolean)
internal data class GrantTime(val now: Long, val trusted: Boolean)
internal data class GrantValue(val status: String, val freshness: String, val reason: String, val until: Long? = null)
internal data class GrantFact(val status: String, val authority: String, val kind: String, val purchase: String, val verification: String, val start: Long, val end: Long?, val revoked: Long?, val verifiedAt: Long, val confirmed: Boolean, val proofValid: Boolean)
internal object GrantProjection {
    val unknown = GrantValue("unknown","unknown","revalidationRequired")
    fun evaluate(g: GrantFact, policy: GrantPolicy, time: GrantTime): GrantValue {
        if (g.revoked != null || g.status == "revoked" || g.purchase in setOf("refunded","revoked")) return GrantValue("revoked","stale","revoked")
        if (!g.confirmed || !g.proofValid || g.authority != "nativeStore" || g.verification != "locallyVerified" || g.purchase != "purchased" || g.kind in setOf("unknown","consumable","platformExtension") || g.start < 0 || g.verifiedAt < 0 || (g.end ?: g.start) < g.start) return unknown
        val perpetual = g.kind == "nonConsumable" && g.end == null
        if (!perpetual && g.end == null) return unknown
        if (g.status == "expired") return GrantValue("expired","stale","expired")
        if (g.status == "suspended") return GrantValue("suspended","stale","suspended")
        if (g.status !in setOf("active","grace")) return unknown
        val trusted = time.trusted && time.now >= g.verifiedAt
        if (trusted && time.now < g.start) return GrantValue("inactive","locallyVerified","notStarted")
        if (trusted && g.end != null && time.now >= g.end) return GrantValue("expired","locallyVerified","expired")
        if (perpetual && policy.mode == GrantOfflinePolicy.preserveVerifiedPerpetual && g.status == "active" && g.start <= g.verifiedAt) return GrantValue("active",if (trusted && time.now-g.verifiedAt < policy.maxAgeMs) "locallyVerified" else "stale","perpetual")
        if (!trusted || policy.maxAgeMs <= 0 || time.now-g.verifiedAt >= policy.maxAgeMs || g.verifiedAt > Long.MAX_VALUE-policy.maxAgeMs) return unknown
        val bound = g.verifiedAt + policy.maxAgeMs
        return GrantValue(g.status,"locallyVerified","validGrant",minOf(g.end ?: bound,bound))
    }
    fun aggregate(values: List<GrantValue>, complete: Boolean): GrantValue {
        for (status in listOf("active","grace")) {
            val matching = values.filter { it.status == status }
            if (matching.isNotEmpty()) return GrantValue(status,if (matching.any { it.freshness == "serverVerified" }) "serverVerified" else if (matching.any { it.freshness == "locallyVerified" }) "locallyVerified" else "stale","validGrant",if (matching.any { it.until == null }) null else matching.mapNotNull { it.until }.maxOrNull())
        }
        if (!complete || values.any { it.status == "unknown" }) return unknown
        return listOf("suspended","expired","revoked","inactive").firstNotNullOfOrNull { state -> values.firstOrNull { it.status == state } } ?: GrantValue("inactive","locallyVerified","noGrant")
    }
}
/** Native-only revalidation input. Verifier must revalidate proof, scope, authority, kind and dates.
 * No production adapter is installed by PSDK-12. Empty definition/delivery means product-only query. */
internal data class GrantOrigin(val context: String,val transaction: String,val item: String,val config: String,val definition: String,val delivery: String,val kind: String,val start: Long,val end: Long?,val sourceVersion: Long,val verifiedAt: Long,val evidenceRef: String)
internal data class GrantRead(val key: String,val value: GrantValue,val revision: Long)
internal data class GrantCursor(val ledger: String,val context: String,val after: String,val revision: Long,val time: GrantTime,val policy: GrantPolicy,val trusted: Boolean)
internal data class GrantPage(val entries: List<GrantRead>,val next: GrantCursor?)

/** Executor-only. No channel registration, application callbacks or storefront/network I/O. */
internal class EntitlementEngine(private val db: SQLiteStorage,private val verifySubscription: (SubscriptionFact)->Boolean = { false },private val fixedTermDuration:(SubscriptionFact)->Long? = { null },private val revalidate: (GrantOrigin) -> Boolean) {
    private val subscriptions=SubscriptionRepository(db,verifySubscription,fixedTermDuration)
    private fun evaluate(g:GrantFact,o:GrantOrigin,policy:GrantPolicy,time:GrantTime):GrantValue {
        val refunded=db.rows("SELECT refunded_quantity FROM adjustment_observations WHERE context_id=? AND item_id=? ORDER BY source_version DESC LIMIT 1",arrayOf(o.context,o.item),1).firstOrNull()?.get(0)
        if(g.kind!="consumable"&&refunded!=null&&refunded!="0") return GrantValue("revoked","stale","verifiedAdjustment",null)
        if(g.kind !in SubscriptionProjection.kinds || g.revoked!=null || g.status=="revoked" || g.purchase in setOf("revoked","refunded")) return GrantProjection.evaluate(g,policy,time)
        if(!g.confirmed || !g.proofValid || g.authority!="nativeStore" || g.verification!="locallyVerified" || g.purchase!="purchased" || g.status !in setOf("active","grace")) return GrantProjection.unknown
        return subscriptions.project(o.context,o.item,policy,time)
    }
    fun recordSubscription(f:SubscriptionFact,policy:GrantPolicy,time:GrantTime,terms:((Boolean)->Unit)?=null) {
        validate(policy,time)
        db.transaction {
            val existing=subscriptions.existing(f)
            if(!existing) {
                val current=LedgerRepository(db).currentRevision(); requireValid(current<9_007_199_254_740_991L); val revision=current+1
                db.execute("UPDATE sdk_meta SET value=? WHERE key='revision'",arrayOf(revision.toString()))
                subscriptions.insert(f,revision)
                terms?.invoke(false)
                val safe=clock(f.context,time,true)
                if(f.status=="revoked") {
                    val jobs=db.rows("SELECT j.id,j.transaction_id,j.state,j.last_error FROM completion_jobs j JOIN transaction_items i ON i.transaction_id=j.transaction_id AND i.context_id=j.context_id WHERE i.context_id=? AND i.id=? AND j.state NOT IN ('completed','blocked','uncertain')",arrayOf(f.context,f.item),3)
                    jobs.forEach{job->
                        val state = if(job[2]=="inFlight" && job[3]=="dispatchReserved") "uncertain" else "blocked"
                        db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,lease_epoch=lease_epoch+1,last_error='subscriptionRevoked' WHERE context_id=? AND id=?",arrayOf(state,f.context,job[0]))
                        db.execute("UPDATE transactions SET completion_state=CASE WHEN completion_state='uncertain' OR EXISTS(SELECT 1 FROM completion_jobs j WHERE j.context_id=transactions.context_id AND j.transaction_id=transactions.id AND j.state='uncertain') THEN 'uncertain' ELSE 'blocked' END WHERE context_id=? AND id=? AND completion_state<>'completed'",arrayOf(f.context,job[1]))
                        db.execute("INSERT INTO event_outbox VALUES(?,?,?,'completionChanged',?,?,?)",arrayOf(revision.toString(),UUID.randomUUID().toString(),f.context,job[0],"{\"state\":\"$state\"}",f.verifiedAt.toString()))
                    }
                }
                run {
                    val keys=db.rows("SELECT DISTINCT e.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions e ON e.context_id=g.context_id AND e.id=g.definition_id WHERE g.context_id=? AND (g.item_id=? OR g.item_id=?)",arrayOf(f.context,f.item,f.predecessor ?: f.item),1024)
                    requireValid(policy.namedMappings || keys.isEmpty())
                    keys.forEach{persistProjection(f.context,it[0]!!,policy,safe,revision)}
                }
            } else terms?.invoke(true)
        }
    }
    // Called inside PurchaseAdjustments' ledger transaction.
    fun reprojectAdjustedItem(storage:SQLiteStorage,context:String,item:String,policy:GrantPolicy,time:GrantTime,revision:Long) {
        requireValid(storage===db);validate(policy,time);val safe=clock(context,time,true)
        val keys=db.rows("SELECT DISTINCT e.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions e ON e.context_id=g.context_id AND e.id=g.definition_id WHERE g.context_id=? AND g.item_id=?",arrayOf(context,item),1024)
        requireValid(policy.namedMappings||keys.isEmpty());keys.forEach{persistProjection(context,it[0]!!,policy,safe,revision)}
    }
    private fun requireValid(ok: Boolean) { if (!ok) throw StorageException(StorageFault.constraint) }
    private fun integer(s: String?): Long = s?.toLongOrNull()?.takeIf { it >= 0 } ?: throw StorageException(StorageFault.corrupt)
    private fun optionalInt(s: String?): Long? = s?.let { integer(it) }
    private fun validate(policy: GrantPolicy,time: GrantTime) { requireValid(time.now in 0..9_007_199_254_740_991L && policy.maxAgeMs in 1..9_007_199_254_740_991L) }
    private val origins = """
    SELECT i.id,t.id,s.config_id,e.id,d.id,i.verified_kind,i.effective_from,i.effective_until,t.source_revision,t.observed_at,t.purchase_state,t.verification_state,t.evidence_ref,d.state,p.kind,p.delivery_policy,m.rule_json,d.confirmed_at
    FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
    JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
    JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id
    JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id
    JOIN product_entitlements m ON m.product_definition_id=p.id AND m.context_id=p.context_id AND m.config_id=p.config_id AND m.rule_version=d.mapping_version
    JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id AND e.context_id=m.context_id AND e.config_id=m.config_id AND e.entitlement_key=d.benefit_key
    WHERE d.context_id=? AND d.id=? AND e.aggregation_policy='any' AND d.quantity=i.quantity
    """.trimIndent()
    private fun origin(context: String,delivery: String): Pair<GrantOrigin,List<String?>> {
        val r = db.rows(origins,arrayOf(context,delivery),1).firstOrNull() ?: throw StorageException(StorageFault.constraint)
        val kind = r[5] ?: throw StorageException(StorageFault.corrupt)
        requireValid(r[6] != null && kind == r[14] && kind !in setOf("unknown","consumable","platformExtension") && r[16] == "{}" && r[13] == "confirmed" && r[17] != null && r[12] != null && r[15] in setOf("applicationConfirmed","sdkManaged"))
        val o = GrantOrigin(context,r[1]!!,r[0]!!,r[2]!!,r[3]!!,delivery,kind,integer(r[6]),optionalInt(r[7]),integer(r[8]),integer(r[9]),r[12]!!)
        requireValid(o.end?.let { it >= o.start } ?: (kind == "nonConsumable"))
        return o to r
    }
    fun rebuildGrant(context: String,delivery: String,policy: GrantPolicy,time: GrantTime) {
        LedgerRepository(db).write { revision ->
            projectInWrite(context,delivery,policy,time,revision)
        }
    }
    // Caller owns the ledger write and its outbox revision.
    fun projectInWrite(context: String,delivery: String,policy: GrantPolicy,time: GrantTime, revision: Long) {
        validate(policy,time); requireValid(policy.namedMappings)
        val (o,r) = origin(context,delivery)
        requireValid(r[10] == "purchased" && r[11] == "locallyVerified")
        requireValid(revalidate(o))
        val existing = db.rows("SELECT id,config_id,effective_from,expires_at,status FROM entitlement_grants WHERE context_id=? AND definition_id=? AND item_id=? AND delivery_id=?",arrayOf(context,o.definition,o.item,delivery),1).firstOrNull()
        if (existing != null) {
            requireValid(existing[1] == o.config && existing[2] == o.start.toString() && existing[3] == o.end?.toString())
        } else {
            db.execute("INSERT INTO entitlement_grants(id,context_id,definition_id,item_id,delivery_id,status,effective_from,expires_at,authority,last_verified_at,source_version,config_id) VALUES(?,?,?,?,?,'active',?,?,'nativeStore',?,?,?)",arrayOf(UUID.randomUUID().toString(),context,o.definition,o.item,delivery,o.start.toString(),o.end?.toString(),o.verifiedAt.toString(),o.sourceVersion.toString(),o.config))
        }
        val key = db.rows("SELECT entitlement_key FROM entitlement_definitions WHERE context_id=? AND id=?",arrayOf(context,o.definition),1).firstOrNull()?.get(0) ?: throw StorageException(StorageFault.corrupt)
        persistProjection(context,key,policy,time,revision)
    }
    private fun clock(context: String,time: GrantTime,record: Boolean): GrantTime {
        val prior = db.rows("SELECT trusted_at FROM entitlement_clock WHERE context_id=?",arrayOf(context),1).firstOrNull()
        val high = prior?.let { integer(it[0]) } ?: 0L
        val trusted = time.trusted && time.now >= high
        if (record && trusted && (prior == null || time.now > high)) {
            db.execute("INSERT OR IGNORE INTO entitlement_clock(context_id,trusted_at) VALUES(?,?)",arrayOf(context,time.now.toString()))
            db.execute("UPDATE entitlement_clock SET trusted_at=? WHERE context_id=?",arrayOf(time.now.toString(),context))
        }
        return GrantTime(time.now,trusted)
    }
    private fun project(context: String,key: String,policy: GrantPolicy,time: GrantTime): GrantValue {
        if (!policy.namedMappings) return GrantProjection.unknown
        val rows = db.rows("SELECT g.delivery_id,g.status,g.authority,g.effective_from,g.expires_at,g.revoked_at,g.last_verified_at,g.source_version,g.config_id,g.definition_id,g.item_id FROM entitlement_grants g JOIN entitlement_definitions e ON e.id=g.definition_id AND e.context_id=g.context_id WHERE g.context_id=? AND e.entitlement_key=?",arrayOf(context,key),1024)
        val values = rows.map { g ->
            if (g[1] == "revoked" || g[5] != null) GrantValue("revoked","stale","revoked") else try {
                val (o,r) = origin(context,g[0]!!)
                val matches = g[8] == o.config && g[9] == o.definition && g[10] == o.item && g[3] == o.start.toString() && g[4] == o.end?.toString() && g[7] == o.sourceVersion.toString() && g[6] == o.verifiedAt.toString()
                evaluate(GrantFact(g[1]!!,g[2]!!,o.kind,r[10]!!,r[11]!!,o.start,o.end,null,o.verifiedAt,true,matches && revalidate(o)),o,policy,time)
            } catch (e: StorageException) { if (e.fault != StorageFault.constraint) throw e; GrantProjection.unknown }
              catch (e: EvidenceException) { GrantProjection.unknown }
        }
        return GrantProjection.aggregate(values,policy.completeCoverage)
    }
    fun productOwnership(context: String,storeProduct: String,policy: GrantPolicy,time: GrantTime): GrantValue {
        validate(policy,time); var value = GrantProjection.unknown
        db.transaction {
            requireValid(db.rows("SELECT id FROM store_products WHERE context_id=? AND id=?",arrayOf(context,storeProduct),1).size == 1)
            val safe = clock(context,time,true)
            val rows = db.rows("SELECT i.id,t.id,s.config_id,i.verified_kind,i.effective_from,i.effective_until,t.source_revision,t.observed_at,t.purchase_state,t.verification_state,t.evidence_ref,p.kind FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id WHERE i.context_id=? AND s.id=?",arrayOf(context,storeProduct),1024)
            val values = rows.map { r ->
                if (r[4] == null || r[10] == null || r[3] == null || r[3] != r[11]) GrantProjection.unknown else try {
                    val o = GrantOrigin(context,r[1]!!,r[0]!!,r[2]!!,"","",r[3]!!,integer(r[4]),optionalInt(r[5]),integer(r[6]),integer(r[7]),r[10]!!)
                    evaluate(GrantFact("active","nativeStore",o.kind,r[8]!!,r[9]!!,o.start,o.end,null,o.verifiedAt,true,revalidate(o)),o,policy,safe)
                } catch (e: EvidenceException) { GrantProjection.unknown }
            }
            value = GrantProjection.aggregate(values,policy.completeCoverage)
        }
        return value
    }
    fun refresh(context: String,key: String,policy: GrantPolicy,time: GrantTime): GrantRead {
        validate(policy,time); requireValid(policy.namedMappings); var output: GrantRead? = null
        LedgerRepository(db).write { revision ->
            requireValid(db.rows("SELECT id FROM entitlement_definitions WHERE context_id=? AND entitlement_key=? LIMIT 1",arrayOf(context,key),1).size == 1)
            output = persistProjection(context,key,policy,time,revision)
        }
        return output ?: throw StorageException(StorageFault.corrupt)
    }
    private fun persistProjection(context: String,key: String,policy: GrantPolicy,time: GrantTime,revision: Long): GrantRead {
        val v = project(context,key,policy,clock(context,time,true))
        val old = db.rows("SELECT status,freshness,reason_code,valid_until FROM entitlements WHERE context_id=? AND entitlement_key=?",arrayOf(context,key),1).firstOrNull()
        val fields = listOf(v.status,v.freshness,v.reason,v.until?.toString())
        db.execute("INSERT OR IGNORE INTO entitlements(context_id,entitlement_key,status,computed_revision,freshness,reason_code) VALUES(?,?,'unknown',?,'unknown','initial')",arrayOf(context,key,revision.toString()))
        db.execute("UPDATE entitlements SET status=?,freshness=?,reason_code=?,valid_until=?,computed_revision=? WHERE context_id=? AND entitlement_key=?",(fields + listOf(revision.toString(),context,key)).toTypedArray())
        if (old != fields) {
            db.execute("INSERT INTO entitlement_history(id,context_id,entitlement_key,from_state,to_state,reason,revision,occurred_at) VALUES(?,?,?,?,?,?,?,?)",arrayOf(UUID.randomUUID().toString(),context,key,old?.get(0) ?: "unknown",v.status,v.reason,revision.toString(),time.now.toString()))
            db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'entitlementChanged',?,?,?)",arrayOf(revision.toString(),UUID.randomUUID().toString(),context,key,"{\"status\":\"${v.status}\"}",time.now.toString()))
        }
        return GrantRead(key,v,revision)
    }
    fun page(context: String,policy: GrantPolicy,time: GrantTime,limit: Int,cursor: GrantCursor? = null): GrantPage {
        validate(policy,time); requireValid(limit in 1..100); var output: GrantPage? = null
        db.transaction {
            requireValid(db.rows("SELECT id FROM contexts WHERE id=?",arrayOf(context),1).size == 1)
            val ledger = db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'"); val revision = LedgerRepository(db).currentRevision()
            if (cursor != null) requireValid(cursor.ledger == ledger && cursor.context == context && cursor.revision == revision && cursor.time == time && cursor.policy == policy && cursor.after.isNotEmpty())
            val safe = clock(context,time,true)
            if (cursor != null) requireValid(cursor.trusted == safe.trusted)
            val keys = if (policy.namedMappings) db.rows("SELECT DISTINCT entitlement_key FROM entitlement_definitions WHERE context_id=? AND entitlement_key>? ORDER BY entitlement_key LIMIT ?",arrayOf(context,cursor?.after ?: "",(limit+1).toString()),limit+1) else emptyList()
            val entries = keys.take(limit).map { GrantRead(it[0]!!,project(context,it[0]!!,policy,safe),revision) }
            output = GrantPage(entries,if (keys.size > limit) GrantCursor(ledger,context,entries.last().key,revision,time,policy,safe.trusted) else null)
        }
        return output ?: throw StorageException(StorageFault.corrupt)
    }
}

/** Native-only normalized lifecycle status. Source version is scoped to one item and authority. */
internal data class SubscriptionFact(val context:String,val item:String,val chain:String,val authority:String,val status:String,val version:Long,val start:Long,val paidUntil:Long?,val effectiveAt:Long,val verifiedAt:Long,val graceUntil:Long?=null,val autoRenew:Boolean?=null,val predecessor:String?=null,val replacementAt:Long?=null,val offerKind:String="unknown",val offerDigest:String?=null,val proofDigest:String) {
    fun fields(): List<String?> = listOf(context,item,version.toString(),chain,authority,status,autoRenew?.let{if(it) "1" else "0"},start.toString(),paidUntil?.toString(),graceUntil?.toString(),effectiveAt.toString(),verifiedAt.toString(),predecessor,replacementAt?.toString(),offerKind,offerDigest,proofDigest)
    companion object {
        fun row(r:List<String?>):SubscriptionFact {
            fun n(i:Int):Long? = r[i]?.let{it.toLongOrNull()?.takeIf{v->v>=0} ?: throw StorageException(StorageFault.corrupt)}
            return SubscriptionFact(r[0]!!,r[1]!!,r[3]!!,r[4]!!,r[5]!!,n(2)!!,n(7)!!,n(8),n(10)!!,n(11)!!,n(9),r[6]?.let{it=="1"},r[12],n(13),r[14]!!,r[15],r[16]!!)
        }
    }
}
internal object SubscriptionProjection {
    val kinds=setOf("autoRenewing","nonRenewing","prepaid","installment")
    val states=setOf("unknown","active","grace","billingRetry","accountHold","paused","cancelled","expired","revoked","pending")
    fun fixedTermEnd(start:Long,durationMs:Long):Long? = if(start<0 || durationMs<=0 || start>Long.MAX_VALUE-durationMs) null else start+durationMs
    // A wall clock alone cannot establish trusted time.
    fun checkSkew(reference:Long,wall:Long,maxSkew:Long):GrantTime = if(reference<0 || wall<0 || maxSkew<0) GrantTime(maxOf(0L,reference),false) else GrantTime(reference,maxOf(reference,wall)-minOf(reference,wall)<=maxSkew)
    fun evaluate(f:SubscriptionFact,policy:GrantPolicy,time:GrantTime):GrantValue {
        val unknown=GrantProjection.unknown
        if(!time.trusted || time.now<f.verifiedAt || time.now<f.effectiveAt) return unknown
        val freshness=if(f.authority=="serverVerified") "serverVerified" else "locallyVerified"
        if(f.status=="revoked") return GrantValue("revoked",freshness,"revoked")
        if(f.status=="expired") return GrantValue("expired",freshness,"expired")
        if(f.status in setOf("unknown","pending")) return unknown
        val paid=f.paidUntil?.takeIf{it>f.start} ?: return unknown
        if(time.now<f.start) return GrantValue("inactive",freshness,"notStarted")
        if(f.status in setOf("billingRetry","accountHold","paused")) return GrantValue("suspended",freshness,f.status)
        val end=if(f.status=="grace") f.graceUntil?.takeIf{it>paid} ?: return unknown else if(f.status in setOf("active","cancelled")) paid else return unknown
        if(time.now>=end) return GrantValue("expired",freshness,"expired")
        val bound=fixedTermEnd(f.verifiedAt,policy.maxAgeMs) ?: return unknown
        if(time.now>=bound) return unknown
        return GrantValue(if(f.status=="grace") "grace" else "active",freshness,f.status,minOf(end,bound))
    }
}
/** Executor-only. Trusted verifier is not supplied through Flutter. */
internal class SubscriptionRepository(private val db:SQLiteStorage,private val verify:(SubscriptionFact)->Boolean,private val fixedTermDuration:(SubscriptionFact)->Long? = { null }) {
    private fun proofValid(f:SubscriptionFact):Boolean {
        if(!verify(f)) return false
        val kind=db.rows("SELECT verified_kind FROM transaction_items WHERE context_id=? AND id=?",arrayOf(f.context,f.item),1).firstOrNull()?.get(0) ?: return false
        if(kind!="nonRenewing") return true
        if(f.autoRenew==true || f.graceUntil!=null || f.predecessor!=null || f.status !in setOf("active","expired","revoked","unknown","pending")) return false
        if(f.status!="active") return true
        val end=fixedTermDuration(f)?.let{SubscriptionProjection.fixedTermEnd(f.start,it)} ?: return false
        return f.paidUntil==end
    }
    private val columns="context_id,item_id,source_version,chain_digest,authority,status,auto_renew,period_start,paid_until,grace_until,effective_at,verified_at,predecessor_item,replacement_at,offer_kind,offer_digest,proof_digest"
    private fun requireValid(ok:Boolean) { if(!ok) throw StorageException(StorageFault.constraint) }
    private fun latest(context:String,item:String,asOf:Long?=null):SubscriptionFact? {
        val filter=if(asOf==null) "" else " AND effective_at<=?"
        return db.rows("SELECT $columns FROM subscription_observations WHERE context_id=? AND item_id=?$filter ORDER BY source_version DESC LIMIT 1",(listOf(context,item)+listOfNotNull(asOf?.toString())).toTypedArray(),1).firstOrNull()?.let(SubscriptionFact::row)
    }
    fun existing(f:SubscriptionFact):Boolean {
        val row=db.rows("SELECT $columns FROM subscription_observations WHERE context_id=? AND item_id=? AND source_version=?",arrayOf(f.context,f.item,f.version.toString()),1).firstOrNull() ?: return false
        requireValid(SubscriptionFact.row(row)==f && proofValid(f)); return true
    }
    fun insert(f:SubscriptionFact,revision:Long) {
        requireValid((listOf(f.version,f.start,f.effectiveAt,f.verifiedAt)+listOfNotNull(f.paidUntil,f.graceUntil,f.replacementAt)).all{it in 0..9_007_199_254_740_991L})
        fun digest(s:String)=s.matches(Regex("[0-9a-f]{64}"))
        requireValid(digest(f.chain)&&digest(f.proofDigest)&&(f.offerDigest?.let(::digest) ?: true)&&f.status in SubscriptionProjection.states)
        requireValid(f.status!="revoked" || f.effectiveAt<=f.verifiedAt)
        requireValid(f.paidUntil?.let{it>f.start} ?: true); requireValid(f.graceUntil?.let{f.paidUntil!=null && it>f.paidUntil} ?: true)
        requireValid((f.predecessor==null)==(f.replacementAt==null))
        val item=db.rows("SELECT i.verified_kind,t.provider,t.purchase_state,t.verification_state FROM transaction_items i JOIN transactions t ON t.context_id=i.context_id AND t.id=i.transaction_id WHERE i.context_id=? AND i.id=?",arrayOf(f.context,f.item),1).firstOrNull() ?: throw StorageException(StorageFault.constraint)
        requireValid(item[0] in SubscriptionProjection.kinds && (item[2]=="purchased" || (f.status=="revoked" && item[2] in setOf("revoked","refunded"))) && item[3] in setOf("locallyVerified","serverVerified"))
        requireValid(f.authority=="serverVerified" || (f.authority=="nativeStore" && item[1]=="apple")); requireValid(proofValid(f))
        latest(f.context,f.item)?.let{p->requireValid(f.version>p.version && f.verifiedAt>=p.verifiedAt && f.effectiveAt>=p.effectiveAt && f.start>=p.start && f.chain==p.chain && f.authority==p.authority && f.predecessor==p.predecessor && f.replacementAt==p.replacementAt && (p.status!="revoked" || f.status=="revoked"))}
        f.predecessor?.takeIf{latest(f.context,f.item)==null}?.let{pre->
            requireValid(f.replacementAt!=null && f.replacementAt>=f.start)
            val p=latest(f.context,pre) ?: throw StorageException(StorageFault.constraint)
            requireValid(p.chain==f.chain && p.authority==f.authority && p.start<f.start && pre!=f.item)
            requireValid(db.rows("SELECT item_id FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND item_id<>? LIMIT 1",arrayOf(f.context,pre,f.item),1).isEmpty())
        }
        db.execute("INSERT INTO subscription_observations($columns,revision) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",(f.fields()+revision.toString()).toTypedArray())
        db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'subscriptionChanged',?,?,?)",arrayOf(revision.toString(),UUID.randomUUID().toString(),f.context,f.item,"{\"status\":\"${f.status}\"}",f.verifiedAt.toString()))
    }
    fun project(context:String,item:String,policy:GrantPolicy,time:GrantTime):GrantValue {
        val f=latest(context,item,time.now) ?: return GrantProjection.unknown
        if(!proofValid(f)) return GrantProjection.unknown
        val successors=db.rows("SELECT DISTINCT item_id FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND replacement_at<=?",arrayOf(context,item,time.now.toString()),2)
        for(row in successors) {
            val next=latest(context,row[0]!!,time.now) ?: continue
            if(next.predecessor==item && next.chain==f.chain && next.authority==f.authority && time.trusted && time.now>=next.verifiedAt && proofValid(next) && next.status in setOf("active","cancelled","grace","expired","revoked","billingRetry","accountHold","paused") && next.paidUntil!=null) return GrantValue("expired",if(next.authority=="serverVerified") "serverVerified" else "locallyVerified","replaced")
            return GrantProjection.unknown
        }
        if(f.replacementAt!=null && time.now<f.replacementAt) return if(time.trusted && time.now>=f.verifiedAt) GrantValue("inactive","stale","replacementScheduled") else GrantProjection.unknown
        val value=SubscriptionProjection.evaluate(f,policy,time)
        val until=value.until ?: return value
        if(value.status !in setOf("active","grace")) return value
        val next=db.rows("SELECT MIN(boundary) FROM (SELECT effective_at AS boundary FROM subscription_observations WHERE context_id=? AND item_id=? AND effective_at>? UNION ALL SELECT replacement_at AS boundary FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND replacement_at>?)",arrayOf(context,item,time.now.toString(),context,item,time.now.toString()),1).firstOrNull()?.get(0)?.toLongOrNull()
        return value.copy(until=minOf(until,next ?: until))
    }
}
