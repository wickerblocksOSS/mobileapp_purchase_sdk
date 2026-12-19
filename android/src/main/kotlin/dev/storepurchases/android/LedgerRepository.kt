package dev.storepurchases.android

import java.io.ByteArrayOutputStream
import java.security.MessageDigest

internal object LedgerIdentity {
    fun canonical(provider: String, appId: String, environment: String, storeId: String): ByteArray {
        val parts = listOf(provider, appId, environment, storeId).map { it.toByteArray(Charsets.UTF_8) }
        if (provider !in setOf("apple", "google") || environment !in setOf("production","test","xcode") || (environment == "xcode" && provider != "apple") || parts[1].size !in 1..512 || parts[3].size !in 1..16384) throw StorageException(StorageFault.constraint)
        return ByteArrayOutputStream().apply {
            write("psdk-store-identity-v1|".toByteArray(Charsets.UTF_8))
            parts.forEach { write("${it.size}:".toByteArray(Charsets.UTF_8)); write(it) }
        }.toByteArray()
    }
    fun digest(provider: String, appId: String, environment: String, storeId: String): String =
        MessageDigest.getInstance("SHA-256").digest(canonical(provider, appId, environment, storeId)).joinToString("") { "%02x".format(it.toInt() and 255) }
}
internal data class LedgerHistoryCursor(val ledgerId: String, val contextId: String, val snapshotRevision: Long, val afterRevision: Long, val afterId: String)
internal data class LedgerHistoryEntry(val id: String, val transactionId: String?, val source: String, val status: String, val revision: Long)
internal data class LedgerHistoryPage(val entries: List<LedgerHistoryEntry>, val snapshotRevision: Long, val next: LedgerHistoryCursor?)

/** Internal executor-only repository; does not grant entitlements or authorize settlement. */
internal class LedgerRepository(private val db: SQLiteStorage) {
    private fun invalid(): Nothing = throw StorageException(StorageFault.constraint)
    private fun text(value: String) { if (value.isEmpty() || value.toByteArray(Charsets.UTF_8).size > 512 || '\u0000' in value) invalid() }
    private fun digest(value: String) { if (!Regex("[0-9a-f]{64}").matches(value)) invalid() }
    fun currentRevision(): Long = db.scalar("SELECT value FROM sdk_meta WHERE key='revision'").toLongOrNull()?.takeIf { it >= 0 } ?: throw StorageException(StorageFault.corrupt)
    fun write(body: (Long) -> Unit) = db.transaction {
        val current = currentRevision(); if (current >= 9_007_199_254_740_991L) invalid()
        val next = current + 1
        db.execute("UPDATE sdk_meta SET value=? WHERE key='revision'", arrayOf(next.toString()))
        body(next)
    }
    fun createContext(id: String, appId: String, provider: String, environment: String, subjectRef: String, configDigest: String, now: Long) {
        listOf(id, appId, subjectRef).forEach(::text); digest(configDigest); if (now < 0) invalid()
        write { db.execute("INSERT INTO contexts(id,app_id,provider,environment,subject_ref,config_hash,epoch,created_at) VALUES(?,?,?,?,?,?,1,?)", arrayOf(id,appId,provider,environment,subjectRef,configDigest,now.toString())) }
    }
    fun recordObserved(id: String, contextId: String, identityDigest: String, observationId: String, eventDigest: String, now: Long) {
        listOf(id,contextId,observationId).forEach(::text); digest(identityDigest); digest(eventDigest); if (now < 0) invalid()
        write { revision ->
            val row = db.rows("SELECT app_id,provider,environment FROM contexts WHERE id=?", arrayOf(contextId), 1).firstOrNull() ?: invalid()
            db.execute("INSERT INTO transactions(id,context_id,app_id,provider,environment,store_identity_digest,purchase_state,verification_state,completion_state,source_revision,observed_at,created_revision) VALUES(?,?,?,?,?,?,'observed','pending','notEligible',0,?,?)", arrayOf(id,contextId,row[0],row[1],row[2],identityDigest,now.toString(),revision.toString()))
            db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,status,observed_at,source_version,created_revision) VALUES(?,?,?,'nativeStore',?,'pending',?,0,?)", arrayOf(observationId,contextId,id,eventDigest,now.toString(),revision.toString()))
        }
    }
    fun addObservedItem(id: String, contextId: String, transactionId: String, identityDigest: String, quantity: Int) {
        listOf(id,contextId,transactionId).forEach(::text); digest(identityDigest); if (quantity <= 0) invalid()
        write { db.execute("INSERT INTO transaction_items(id,context_id,transaction_id,item_identity_digest,quantity,verified_kind) VALUES(?,?,?,?,?,'unknown')", arrayOf(id,contextId,transactionId,identityDigest,quantity.toString())) }
    }
    fun history(contextId: String, limit: Int, cursor: LedgerHistoryCursor? = null): LedgerHistoryPage {
        text(contextId); if (limit !in 1..100) invalid()
        val ledgerId = db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'"); val current = currentRevision()
        if (db.rows("SELECT id FROM contexts WHERE id=?", arrayOf(contextId), 1).size != 1) invalid()
        val snapshot = cursor?.snapshotRevision ?: current; val after = cursor?.afterRevision ?: 0; val afterId = cursor?.afterId ?: ""
        if (cursor != null) {
            text(cursor.afterId)
            if (cursor.ledgerId != ledgerId || cursor.contextId != contextId || after <= 0 || after > snapshot || snapshot > current) invalid()
            if (db.rows("SELECT id FROM observations WHERE context_id=? AND created_revision=? AND id=?", arrayOf(contextId,after.toString(),afterId), 1).size != 1) invalid()
        }
        val rows = db.rows("SELECT id,transaction_id,source,status,created_revision FROM observations WHERE context_id=? AND created_revision<=? AND created_revision>=? AND (created_revision>? OR (created_revision=? AND id>?)) ORDER BY created_revision,id LIMIT ?", arrayOf(contextId,snapshot.toString(),after.toString(),after.toString(),after.toString(),afterId,(limit+1).toString()), limit+1)
        val entries = rows.take(limit).map { row -> LedgerHistoryEntry(row[0]!!,row[1],row[2]!!,row[3]!!,row[4]!!.toLong()) }
        val next = if (rows.size > limit) entries.last().let { LedgerHistoryCursor(ledgerId,contextId,snapshot,it.revision,it.id) } else null
        return LedgerHistoryPage(entries,snapshot,next)
    }
}
