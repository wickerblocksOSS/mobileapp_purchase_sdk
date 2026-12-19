package dev.storepurchases.android

import java.io.ByteArrayOutputStream
import java.security.interfaces.RSAPublicKey
import java.util.UUID
import org.json.JSONObject

internal data class ObservedItem(val sku: String, val quantity: Int)
/** Native-only proof factory. No Dart input or raw verified flag. Local signed Play
 * receipt authenticity is not evidence of refund, subscription expiry or current ownership. */
internal class VerifiedStoreObservation private constructor(
    val binding: EvidenceBinding, proof: ByteArray, items: List<ObservedItem>,
    val state: String, val sourceVersion: Long, val purchasedAt: Long, val revokedAt: Long?
) {
    private val bytes = proof.copyOf()
    val proof get() = bytes.copyOf()
    val items = items.toList()
    companion object {
        fun google(key: RSAPublicKey, originalJson: String, signatureBase64: String, binding: EvidenceBinding,
                   actualPackage: String, expectedAccountId: String?): VerifiedStoreObservation {
            val proof = PlayEvidenceClaims.proof(key, originalJson, signatureBase64, binding, actualPackage, expectedAccountId)
            val claim = JSONObject(originalJson)
            // Only explicit signed purchased state is accepted. No inference from a missing field.
            val state = claim.opt("purchaseState")
            val purchased = claim.opt("purchaseTime")
            val rawQuantity = claim.opt("quantity")
            fun integer(v: Any?): Long? = when (v) { is Int -> v.toLong(); is Long -> v; else -> null }
            if (integer(state) != 0L || integer(purchased) == null || integer(purchased)!! < 0L || binding.products.size != 1) throw EvidenceException(EvidenceFault.invalid)
            // Multi-SKU and per-line quantities need authoritative line-item evidence in later adapter PRs.
            val quantity = if (!claim.has("quantity")) 1L else integer(rawQuantity) ?: throw EvidenceException(EvidenceFault.invalid)
            if (quantity !in 1L..2147483647L) throw EvidenceException(EvidenceFault.invalid)
            return VerifiedStoreObservation(binding,proof,listOf(ObservedItem(binding.products.single(),quantity.toInt())),"purchased",0,integer(purchased)!!,null)
        }
    }
}
internal data class IngestionResult(val disposition: String, val transactionId: String?, val revision: Long)
private class DuplicateObservation(val result: IngestionResult): Exception()
internal object ObservationTransition {
    fun accepts(currentState: String?, verification: String?, currentVersion: Long, incoming: String, version: Long): Boolean {
        if (incoming !in setOf("purchased","revoked") || version < 0) return false
        if (verification == "serverVerified" || currentState in setOf("revoked","refunded","expired")) return false
        return verification != "locallyVerified" || version > currentVersion
    }
}
/** Native executor only. Protected write and SQL reference share a writer fence. */
internal class TransactionReducer(private val db: SQLiteStorage, private val evidence: ProtectedEvidence) {
    private fun key(parts: List<String>): String = ProtectedEvidence.sha256(ByteArrayOutputStream().apply {
        write("psdk-ingestion-v1|".toByteArray(Charsets.UTF_8))
        parts.forEach { val bytes = it.toByteArray(Charsets.UTF_8); write("${bytes.size}:".toByteArray(Charsets.UTF_8)); write(bytes) }
    }.toByteArray())
    private fun uuid() = UUID.randomUUID().toString()
    private fun context(b: EvidenceBinding): List<String?> {
        b.prefix()
        val row = db.rows("SELECT app_id,provider,environment,subject_ref,config_hash FROM contexts WHERE id=?",arrayOf(b.contextId),1).firstOrNull()
        if (row == null || row.take(4) != listOf(b.appId,b.provider,b.environment,b.subjectRef)) throw EvidenceException(EvidenceFault.mismatch)
        return row
    }
    private fun existing(b: EvidenceBinding): List<String?>? {
        val row = db.rows("SELECT id,context_id,purchase_state,verification_state,source_revision FROM transactions WHERE store_identity_digest=?",arrayOf(b.identityDigest),1).firstOrNull()
        if (row != null && row[1] != b.contextId) throw EvidenceException(EvidenceFault.mismatch)
        return row
    }
    private fun duplicate(b: EvidenceBinding, event: String) {
        val row = db.rows("SELECT transaction_id,created_revision FROM observations WHERE context_id=? AND source='nativeStore' AND source_event_key=?",arrayOf(b.contextId,event),1).firstOrNull() ?: return
        throw DuplicateObservation(IngestionResult("duplicate",row[0],row[1]?.toLongOrNull() ?: throw StorageException(StorageFault.corrupt)))
    }
    private fun append(b: EvidenceBinding, tx: String?, event: String, ref: String?, status: String, version: Long, now: Long, revision: Long) {
        db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,evidence_ref,status,observed_at,source_version,created_revision) VALUES(?,?,?,'nativeStore',?,?,?,?,?,?)",arrayOf(uuid(),b.contextId,tx,event,ref,status,now.toString(),version.toString(),revision.toString()))
    }
    private fun outbox(b: EvidenceBinding, tx: String?, event: String, disposition: String, now: Long, revision: Long) {
        db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'transactionObservation',?,?,?)",arrayOf(revision.toString(),key(listOf(b.contextId,event)),b.contextId,tx ?: b.identityDigest,"{\"disposition\":\"$disposition\"}",now.toString()))
    }
    fun recordHint(b: EvidenceBinding, status: String, now: Long): IngestionResult {
        if (status !in setOf("pending","rejected","unavailable") || now < 0) throw StorageException(StorageFault.constraint)
        val event = key(listOf("hint",b.identityDigest,status)); var result: IngestionResult? = null
        try { LedgerRepository(db).write { revision ->
            context(b); val tx = existing(b)?.get(0); duplicate(b,event)
            append(b,tx,event,null,status,0,now,revision); outbox(b,tx,event,status,now,revision)
            result = IngestionResult(status,tx,revision)
        } } catch (e: DuplicateObservation) { return e.result }
        return result ?: throw StorageException(StorageFault.corrupt)
    }
    fun ingest(claim: VerifiedStoreObservation, now: Long, permanentMapping: String? = null, consumableMapping: String? = null,
               onPermanent: ((String) -> Unit)? = null): IngestionResult {
        val result = reduce(claim, now, permanentMapping, consumableMapping)
        if (permanentMapping != null && claim.state == "purchased" && result.disposition != "stale") {
            result.transactionId?.let { onPermanent?.invoke(it) }
        }
        return result
    }

    private fun reduce(claim: VerifiedStoreObservation, now: Long, permanentMapping: String?, consumableMapping: String?): IngestionResult {
        if (permanentMapping != null && consumableMapping != null) throw EvidenceException(EvidenceFault.mismatch)
        val b = claim.binding; b.prefix()
        if (now < 0 || claim.purchasedAt < 0 || claim.sourceVersion < 0 || claim.state !in setOf("purchased","revoked") || claim.items.size !in 1..128 || claim.items.any { it.quantity <= 0 } || claim.items.size != b.products.size || claim.items.map { it.sku }.toSet() != b.products.toSet()) throw EvidenceException(EvidenceFault.mismatch)
        val proof = claim.proof; val event = key(listOf("verified",b.identityDigest,ProtectedEvidence.sha256(proof)))
        var result: IngestionResult? = null
        try { LedgerRepository(db).write { revision ->
            val ctx = context(b); val prior = existing(b); duplicate(b,event)
            val accepted = ObservationTransition.accepts(prior?.get(2),prior?.get(3),prior?.get(4)?.toLongOrNull() ?: 0,claim.state,claim.sourceVersion)
            val tx = prior?.get(0) ?: uuid()
            if (accepted && prior != null) {
                val oldItems = db.rows("SELECT item_identity_digest,quantity FROM transaction_items WHERE transaction_id=?",arrayOf(tx),128)
                val expectedItems = claim.items.map { listOf(key(listOf("item",b.identityDigest,it.sku)),it.quantity.toString()) }
                if (oldItems.isNotEmpty() && (oldItems.size != expectedItems.size || oldItems.any { it !in expectedItems })) throw EvidenceException(EvidenceFault.mismatch)
            }
            val ref = evidence.insert(b,proof)
            if (!evidence.load(ref,b).contentEquals(proof)) throw EvidenceException(EvidenceFault.corrupt)
            if (accepted) {
                if (prior == null) db.execute("INSERT INTO transactions(id,context_id,app_id,provider,environment,store_identity_digest,purchase_state,verification_state,completion_state,evidence_ref,purchased_at,source_revision,observed_at,created_revision) VALUES(?,?,?,?,?,?,?,'locallyVerified','notEligible',?,?,?,?,?)",arrayOf(tx,b.contextId,b.appId,b.provider,b.environment,b.identityDigest,claim.state,ref.wire,claim.purchasedAt.toString(),claim.sourceVersion.toString(),now.toString(),revision.toString()))
                else db.execute("UPDATE transactions SET purchase_state=?,verification_state='locallyVerified',evidence_ref=?,purchased_at=?,source_revision=?,observed_at=? WHERE id=? AND context_id=?",arrayOf(claim.state,ref.wire,claim.purchasedAt.toString(),claim.sourceVersion.toString(),now.toString(),tx,b.contextId))
                for (item in claim.items) {
                    val identity = key(listOf("item",b.identityDigest,item.sku))
                    val mapped = db.rows("SELECT s.id,d.kind,d.delivery_policy,s.base_plan,s.purchase_option FROM store_products s JOIN product_definitions d ON d.context_id=s.context_id AND d.id=s.definition_id JOIN config_revisions c ON c.id=s.config_id AND c.context_id=s.context_id WHERE s.context_id=? AND s.provider=? AND s.sku=? AND c.hash=? LIMIT 2",arrayOf(b.contextId,b.provider,item.sku,ctx[4] ?: throw StorageException(StorageFault.corrupt)),2)
                    val mapping = if (permanentMapping != null) {
                        mapped.singleOrNull()?.takeIf { it[0] == permanentMapping && it[1] == "nonConsumable" && it[3] == "" && !it[4].isNullOrBlank() } ?: throw EvidenceException(EvidenceFault.mismatch)
                    } else if (consumableMapping != null) {
                        mapped.singleOrNull()?.takeIf { it[0] == consumableMapping && it[1] == "consumable" && it[2] in setOf("applicationConfirmed","backendConfirmed") && it[3] == "" && !it[4].isNullOrBlank() } ?: throw EvidenceException(EvidenceFault.mismatch)
                    } else mapped.singleOrNull()?.takeIf { it[3] == "" && it[4] == "" }
                    val old = db.rows("SELECT id,quantity FROM transaction_items WHERE transaction_id=? AND item_identity_digest=?",arrayOf(tx,identity),1).firstOrNull()
                    if (old != null) { if (old[1] != item.quantity.toString()) throw EvidenceException(EvidenceFault.mismatch) }
                    else {
                        val itemId = uuid()
                        db.execute("INSERT INTO transaction_items(id,context_id,transaction_id,item_identity_digest,store_product_id,quantity,verified_kind,effective_from) VALUES(?,?,?,?,?,?,?,?)",arrayOf(itemId,b.contextId,tx,identity,mapping?.get(0),item.quantity.toString(),if(permanentMapping!=null) "nonConsumable" else if(consumableMapping!=null) "consumable" else "unknown",if(permanentMapping!=null) claim.purchasedAt.toString() else null))
                        if (claim.state == "purchased" && mapping != null) db.execute("INSERT INTO delivery_records(id,context_id,item_id,benefit_key,quantity,state,idempotency_key,mapping_version,created_at) VALUES(?,?,?,?,?,'unknown',?,1,?)",arrayOf(uuid(),b.contextId,itemId,if(consumableMapping!=null) "consumableUnits" else "pendingPolicy",item.quantity.toString(),key(listOf("intent",identity)),now.toString()))
                    }
                }
                if (claim.state == "revoked" && claim.revokedAt != null) {
                    db.execute("UPDATE entitlement_grants SET status='revoked',revoked_at=?,source_version=? WHERE context_id=? AND item_id IN (SELECT id FROM transaction_items WHERE context_id=? AND transaction_id=?) AND status<>'revoked' AND authority='nativeStore' AND source_version<=?",arrayOf(claim.revokedAt.toString(),claim.sourceVersion.toString(),b.contextId,b.contextId,tx,claim.sourceVersion.toString()))
                    val affected = "SELECT d.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions d ON d.id=g.definition_id AND d.context_id=g.context_id WHERE g.context_id=? AND g.authority='nativeStore' AND g.status='revoked' AND g.source_version=? AND g.revoked_at=? AND g.item_id IN (SELECT id FROM transaction_items WHERE context_id=? AND transaction_id=?)"
                    val affectedArgs = arrayOf(b.contextId,claim.sourceVersion.toString(),claim.revokedAt.toString(),b.contextId,tx)
                    db.execute("INSERT INTO entitlement_history(id,context_id,entitlement_key,from_state,to_state,reason,revision,occurred_at) SELECT lower(hex(randomblob(16))),context_id,entitlement_key,status,'unknown','reprojectionRequired',?,? FROM entitlements WHERE context_id=? AND status<>'unknown' AND entitlement_key IN (" + affected + ")",arrayOf(revision.toString(),now.toString(),b.contextId) + affectedArgs)
                    db.execute("UPDATE entitlements SET status='unknown',computed_revision=?,freshness='unknown',reason_code='reprojectionRequired' WHERE context_id=? AND entitlement_key IN (" + affected + ")",arrayOf(revision.toString(),b.contextId) + affectedArgs)
                    db.execute("UPDATE completion_jobs SET state=CASE WHEN state='inFlight' AND last_error='dispatchReserved' THEN 'uncertain' ELSE 'blocked' END,owner=NULL,lease_until=NULL,lease_epoch=lease_epoch+1,last_error='transactionRevoked' WHERE context_id=? AND transaction_id=? AND state NOT IN ('completed','blocked','uncertain')",arrayOf(b.contextId,tx))
                    db.execute("UPDATE transactions SET completion_state=CASE WHEN completion_state='uncertain' OR EXISTS(SELECT 1 FROM completion_jobs j WHERE j.context_id=transactions.context_id AND j.transaction_id=transactions.id AND j.state='uncertain') THEN 'uncertain' ELSE 'blocked' END WHERE id=? AND completion_state<>'completed'",arrayOf(tx))
                }
            }
            val disposition = if (accepted) claim.state else "stale"
            append(b,tx,event,ref.wire,if (accepted) "locallyVerified" else "stale",claim.sourceVersion,now,revision)
            outbox(b,tx,event,disposition,now,revision); result = IngestionResult(disposition,tx,revision)
        } } catch (e: DuplicateObservation) { return e.result }
        return result ?: throw StorageException(StorageFault.corrupt)
    }
}
