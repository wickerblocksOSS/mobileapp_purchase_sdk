package dev.storepurchases.android

import java.security.interfaces.RSAPublicKey
import org.json.JSONObject

/** Native allowlist. Use a dedicated permanent SKU with one purchase option. */
data class PlayPermanentProduct(val sku:String,val purchaseOptionId:String,val entitlementKey:String)

/** Keep the same instance while a login is active. Reconstruct the account
 * from trusted native storage on process startup, including worker-only starts. */
class PlayPermanentAccount(
    val handle:String, val installationHash:String, val packageName:String,
    val environment:String, val obfuscatedAccountId:String, val verificationPublicKey:String,
    products:Map<String,PlayPermanentProduct>
) {
    internal val catalog=products.toMap()
    internal val hash=installationHash.removePrefix("psdk-config-v1:")
    private fun digest(value:String)=ProtectedEvidence.sha256(value.toByteArray())
    internal val id=digest("psdk.play.subject.1|$packageName|$environment|$obfuscatedAccountId")
    internal val config=digest("psdk.play.config.1|$id|$hash")
    internal val definitions=catalog.map { (k,p) -> p.sku to digest("definition|$config|$k") }.toMap()
    internal val scope=PlayPermanentScope(id,packageName,environment,id,obfuscatedAccountId,config,definitions)
    init {
        require(installationHash=="psdk-config-v1:$hash" && EvidenceReference.isDigest(hash))
        require(WireProtocol.id(handle)!=null && packageName.isNotBlank() && environment in setOf("production","test"))
        require(catalog.size in 1..128 && definitions.size==catalog.size)
        require(catalog.all { (k,p) -> listOf(k,p.sku,p.purchaseOptionId,p.entitlementKey).all { WireProtocol.id(it)!=null } &&
            p.entitlementKey!="pendingPolicy" })
        scope.validate()
    }
    fun acknowledgementScope(contextId:String,configId:String):PlayAcknowledgementScope? =
        if(contextId==id && configId==config) PlayAcknowledgementScope(packageName,environment,id,
            obfuscatedAccountId,verificationPublicKey,definitions.toMap(),5,30000,30000) else null

    internal fun prepare(db:SQLiteStorage,now:Long) {
        if(db.rows("SELECT id FROM contexts WHERE id=?",arrayOf(id),1).isEmpty()) {
            LedgerRepository(db).write {
                db.execute("INSERT INTO contexts VALUES(?,?,'google',?,?,?,1,?)",
                    arrayOf(id,packageName,environment,id,hash,now.toString()))
                db.execute("INSERT INTO config_revisions VALUES(?,?,?,'{}',?)",arrayOf(config,id,hash,now.toString()))
                for(key in catalog.values.map { it.entitlementKey }.toSet()) {
                    db.execute("INSERT INTO entitlement_definitions VALUES(?,?,?,'any',?)",
                        arrayOf(digest("benefit|$config|$key"),id,key,config))
                }
                for((key,p) in catalog) {
                    val definition=definitions.getValue(p.sku)
                    db.execute("INSERT INTO product_definitions VALUES(?,?,?,'nonConsumable','sdkManaged',?)",arrayOf(definition,id,key,config))
                    db.execute("INSERT INTO store_products(id,context_id,definition_id,config_id,sku,purchase_option,provider) VALUES(?,?,?,?,?,?,'google')",
                        arrayOf(storeID(p.sku),id,definition,config,p.sku,p.purchaseOptionId))
                    db.execute("INSERT INTO product_entitlements VALUES(?,?,?,?,1,'{}')",
                        arrayOf(id,config,definition,digest("benefit|$config|${p.entitlementKey}")))
                }
            }
        }
        val rows=db.rows("""
            SELECT p.logical_key,s.sku,s.purchase_option,e.entitlement_key,p.id,s.id
            FROM contexts c JOIN config_revisions f ON f.context_id=c.id AND f.hash=c.config_hash
            JOIN product_definitions p ON p.context_id=c.id AND p.config_id=f.id
            JOIN store_products s ON s.context_id=c.id AND s.config_id=f.id AND s.definition_id=p.id
            JOIN product_entitlements m ON m.context_id=c.id AND m.config_id=f.id AND m.product_definition_id=p.id
            JOIN entitlement_definitions e ON e.context_id=c.id AND e.config_id=f.id AND e.id=m.entitlement_definition_id
            WHERE c.id=? AND c.app_id=? AND c.environment=? AND c.subject_ref=? AND c.epoch=1 AND c.provider='google'
            AND f.id=? AND f.hash=? AND s.provider='google' AND s.base_plan='' AND p.kind='nonConsumable'
            AND p.delivery_policy='sdkManaged' AND m.rule_json='{}' AND m.rule_version=1 AND e.aggregation_policy='any'
        """.trimIndent(),arrayOf(id,packageName,environment,id,config,hash),128)
        if(rows.size!=catalog.size || rows.toSet()!=catalog.map { (k,p) ->
            listOf(k,p.sku,p.purchaseOptionId,p.entitlementKey,definitions.getValue(p.sku),storeID(p.sku))
        }.toSet()) throw StorageException(StorageFault.constraint)
    }
    internal fun storeID(sku:String)=digest("store|$config|$sku")
}

/** Implement on Application. Accessors must be thread safe and nonblocking.
 * The deadline comes from host policy, including delayed approval semantics. */
interface PlayPermanentHost:PlayAcknowledgementHost {
    fun activePlayAccount():PlayPermanentAccount?
    fun acknowledgementDeadlineMillis(sku:String,purchasedAt:Long,observedAt:Long):Long?
    override fun resolveAcknowledgementScope(contextId:String,configId:String)=
        activePlayAccount()?.acknowledgementScope(contextId,configId)
}

internal data class PlayDelivery(val product:String,val job:String?,val pending:Boolean)

/** Runs entirely on the serialized ledger executor with a fresh INAPP query. */
internal class PlayPermanentLedger(private val db:SQLiteStorage, private val evidence:ProtectedEvidence,
    private val account:PlayPermanentAccount,private val key:RSAPublicKey,private val host:PlayPermanentHost) {
    private val scope=account.scope
    private val ctx=account.id
    private fun valid(ok:Boolean) { if(!ok) throw EvidenceException(EvidenceFault.mismatch) }
    private fun proof(receipt:PlayReceipt):EvidenceBinding {
        valid(receipt.pendingUpdate==null && receipt.quantity==1)
        return when(receipt.state) {
            2 -> PlayReceiptVerification.pending(scope,receipt,key).also {
                val json=JSONObject(receipt.json)
                valid(!json.has("quantity") || json.opt("quantity") in listOf<Any>(1,1L))
            }
            1 -> PlayReceiptVerification.purchased(scope,receipt,key).binding
            else -> throw EvidenceException(EvidenceFault.invalid)
        }
    }
    fun correlate(launch:PlayLaunch,now:Long):CheckoutTicket {
        val ticket=launch.ticket
        if(ticket.state!="mayHaveSubmitted") return ticket
        val journal=CheckoutJournal(db)
        val update=launch.update
        if(launch.code==7 || update?.code==7) return journal.launchRejected(ticket,now)
        if(launch.code==1 || update?.code==1) return journal.observe(ticket,now,CheckoutOutcome.storeCancelled)
        val receipt=update?.receipts?.singleOrNull()
        if(launch.code==0 && update?.code==0 && receipt!=null &&
            ticket.product==account.definitions[receipt.products.singleOrNull()]) {
            val binding=try { proof(receipt) } catch(_:EvidenceException) { null }
            // An out-of-band callback for an older purchase cannot close a
            // newer checkout, even if the SKU and account happen to match.
            val signedAt=if(binding==null) null else when(val value=JSONObject(receipt.json).opt("purchaseTime")) {
                is Long -> value
                is Int -> value.toLong()
                else -> null
            }
            val created=db.rows("SELECT created_at FROM checkout_attempts WHERE context_id=? AND id=?",
                arrayOf(ctx,ticket.id),1).singleOrNull()?.get(0)?.toLongOrNull()
            if(binding!=null && created!=null && signedAt!=null && signedAt in created..now && db.rows("SELECT 1 FROM observations WHERE context_id=? AND source IN ('playCallback','checkoutResolution') AND source_event_key=? LIMIT 1",
                    arrayOf(ctx,binding.identityDigest),1).isEmpty()) {
                return journal.bindPlay(ticket,binding.identityDigest,now,receipt.state==2)
            }
        }
        return journal.observe(ticket,now,CheckoutOutcome.uncertain)
    }
    fun apply(receipt:PlayReceipt,now:Long):PlayDelivery {
        valid(host.activePlayAccount()===account && receipt.pendingUpdate==null)
        val sku=receipt.products.singleOrNull() ?: throw EvidenceException(EvidenceFault.invalid)
        val product=account.catalog.entries.singleOrNull { it.value.sku==sku }?.key ?: throw EvidenceException(EvidenceFault.mismatch)
        val reducer=TransactionReducer(db,evidence)
        if(receipt.state==2) {
            reducer.recordHint(proof(receipt),"pending",now)
            return PlayDelivery(product,null,true)
        }
        val claim=PlayReceiptVerification.purchased(scope,receipt,key)
        valid(claim.purchasedAt<=now && JSONObject(receipt.json).opt("acknowledged")==receipt.acknowledged)
        val binding=claim.binding
        val tx=reducer.ingest(claim,now,account.storeID(sku)).transactionId ?: throw EvidenceException(EvidenceFault.missing)
        fun verify(o:SettlementOrigin):Boolean {
            if(host.activePlayAccount()!==account || o.context!=ctx || o.transaction!=tx ||
                o.action!="acknowledge" || o.sourceRevision!=claim.sourceVersion) return false
            val stored=EvidenceLedger(db,evidence).load(binding,tx)
            return AckProof.verifyStored(stored,key,binding,scope,claim.purchasedAt)
        }
        val history=ObservedHistoryScope(ctx,scope.app,"google",scope.environment,scope.subject,account.hash,1)
        val pipeline=LedgerPipeline(db,history,"local",GrantPolicy(GrantOfflinePolicy.preserveVerifiedPerpetual,300000,true,false),
            { if(receipt.acknowledged) now else host.acknowledgementDeadlineMillis(sku,claim.purchasedAt,now)
                ?: throw StorageException(StorageFault.constraint) },::verify)
        pipeline.advance(tx,GrantTime(now,true))
        val row=db.rows("""
            SELECT j.id,j.state,t.evidence_ref FROM transactions t JOIN completion_jobs j ON j.transaction_id=t.id AND j.context_id=t.context_id
            JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id
            JOIN delivery_records d ON d.item_id=i.id AND d.context_id=t.context_id
            JOIN entitlement_grants g ON g.delivery_id=d.id AND g.context_id=t.context_id
            WHERE t.id=? AND t.context_id=? AND t.purchase_state='purchased' AND t.verification_state='locallyVerified'
            AND t.purchased_at=? AND i.store_product_id=? AND j.action='acknowledge' AND i.quantity=1
            AND d.state='confirmed' AND g.status='active' AND g.revoked_at IS NULL
            AND NOT EXISTS(SELECT 1 FROM adjustment_observations WHERE item_id=i.id)
        """.trimIndent(),arrayOf(tx,ctx,claim.purchasedAt.toString(),account.storeID(sku)),2).singleOrNull()
            ?: throw EvidenceException(EvidenceFault.mismatch)
        val job=row[0]!!
        val origin=SettlementOrigin(ctx,tx,"google",row[2]!!,"acknowledge",claim.sourceVersion)
        valid(verify(origin))
        val attempt=db.rows("""
            SELECT a.id FROM observations o JOIN checkout_attempts a ON o.id='play-'||a.id AND a.context_id=o.context_id
            WHERE o.context_id=? AND o.source='playCallback' AND o.source_event_key=? AND a.product_id=?
            AND a.config_id=? AND a.state IN ('pending','submissionUnknown')
        """.trimIndent(),arrayOf(ctx,binding.identityDigest,account.definitions.getValue(sku),account.config),1).singleOrNull()?.get(0)
        if(attempt!=null) {
            val journal=CheckoutJournal(db)
            journal.observe(journal.current(ctx,attempt),now,CheckoutOutcome.verifiedResolved,tx) { verify(origin) }
        }
        if(receipt.acknowledged && row[1] !in setOf("completed","inFlight")) {
            CompletionScheduler(db,::verify).reconcileCompleted(ctx,job,now) { it==origin }
        }
        return PlayDelivery(product,job.takeUnless { row[1]=="completed" || (receipt.acknowledged && row[1]!="inFlight") },false)
    }
}
