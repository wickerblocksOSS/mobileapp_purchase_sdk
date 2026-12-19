package dev.storepurchases.android

internal data class ReplayCursor(val ledgerId: String, val contextId: String, val revision: Long, val eventId: String? = null)
internal data class LedgerEvent(val id: String, val type: String, val entity: String, val revision: Long, val timestamp: Long)
internal data class ReplayPage(val events: List<LedgerEvent>, val next: ReplayCursor, val hasMore: Boolean, val resyncRequired: Boolean)
internal data class LedgerSnapshot(val cursor: ReplayCursor, val transactions: List<List<String?>>, val entitlements: List<List<String?>>, val deliveries: List<List<String?>>, val checkouts: List<List<String?>>, val recovery: List<List<String?>>)

/** Executor-only. Context must be authenticated by the native engine before use. */
internal class EventRepository(private val db: SQLiteStorage) {
    private fun invalid(): Nothing = throw StorageException(StorageFault.constraint)
    private fun corrupt(): Nothing = throw StorageException(StorageFault.corrupt)
    private fun head(context: String): ReplayCursor {
        if (context.isEmpty() || context.toByteArray().size > 512 || db.rows("SELECT id FROM contexts WHERE id=?", arrayOf(context), 1).size != 1) invalid()
        return ReplayCursor(db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'"), context, LedgerRepository(db).currentRevision())
    }
    private fun floor(context: String): Long {
        val row = db.rows("SELECT through_revision FROM event_replay_floor WHERE context_id=?",arrayOf(context),1).firstOrNull() ?: return 0
        return row[0]?.toLongOrNull()?.takeIf { it >= 0 } ?: corrupt()
    }
    fun replay(context: String, after: ReplayCursor, limit: Int = 32): ReplayPage {
        if (limit !in 1..32) invalid()
        var result: ReplayPage? = null
        db.transaction {
            val h = head(context); val f = floor(context)
            if (f > h.revision) corrupt()
            if (after.contextId != context || after.revision < 0) invalid()
            if (after.ledgerId != h.ledgerId || after.revision > h.revision || after.revision < f || (after.revision == f && after.eventId != null)) {
                result = ReplayPage(emptyList(),h,false,true); return@transaction
            }
            if (after.eventId != null) {
                if (after.eventId.isEmpty() || after.eventId.toByteArray().size > 128) invalid()
                if (db.rows("SELECT event_id FROM event_outbox WHERE context_id=? AND revision=? AND event_id=?",arrayOf(context,after.revision.toString(),after.eventId),1).size != 1) {
                    result = ReplayPage(emptyList(),h,false,true); return@transaction
                }
            }
            val r = after.revision.toString()
            val rows = db.rows("SELECT event_id,type,entity_ref,revision,created_at FROM event_outbox WHERE context_id=? AND revision<=? AND (revision>? OR (revision=? AND ?='1' AND event_id>?)) ORDER BY revision,event_id LIMIT ?",arrayOf(context,h.revision.toString(),r,r,if(after.eventId==null) "0" else "1",after.eventId ?: "",(limit+1).toString()),limit+1)
            val known = setOf("transactionObservation","entitlementChanged","checkoutChanged","verificationChanged","deliveryRequested","deliveryChanged","completionChanged","subscriptionChanged","adjustmentRequested","adjustmentChanged","recoveryChanged","reconciliationChanged","diagnostic")
            val events = rows.take(limit).map { row ->
                val id = row[0] ?: corrupt(); val type = row[1] ?: corrupt(); val entity = row[2] ?: corrupt()
                val rev = row[3]?.toLongOrNull() ?: corrupt(); val time = row[4]?.toLongOrNull()?.takeIf { it >= 0 } ?: corrupt()
                if (id.isEmpty() || id.toByteArray().size > 128 || entity.isEmpty() || entity.toByteArray().size > 512) corrupt()
                LedgerEvent(id,if(type in known) type else "unknown",if(type in known) entity else "unknown",rev,time)
            }
            val more = rows.size > limit
            val next = if(more) h.copy(revision=events.last().revision,eventId=events.last().id) else h
            result = ReplayPage(events,next,more,false)
        }
        return result ?: corrupt()
    }
    fun snapshot(context: String, limit: Int = 100): LedgerSnapshot {
        if(limit !in 1..100) invalid()
        var result: LedgerSnapshot? = null
        db.transaction {
            val h = head(context)
            fun read(sql: String): List<List<String?>> = db.rows(sql,arrayOf(context,(limit+1).toString()),limit+1).also { if(it.size>limit) invalid() }
            result = LedgerSnapshot(h,
                read("SELECT id,purchase_state,verification_state,completion_state FROM transactions WHERE context_id=? ORDER BY id LIMIT ?"),
                read("SELECT entitlement_key,status,freshness,valid_until FROM entitlements WHERE context_id=? ORDER BY entitlement_key LIMIT ?"),
                read("SELECT id,state,quantity FROM delivery_records WHERE context_id=? ORDER BY id LIMIT ?"),
                read("SELECT id,state FROM checkout_attempts WHERE context_id=? ORDER BY id LIMIT ?"),
                read("SELECT id,kind,state FROM reconciliation_jobs WHERE context_id=? ORDER BY id LIMIT ?"))
        }
        return result ?: corrupt()
    }
    fun prune(context: String, through: Long) = db.transaction {
        val h=head(context); val old=floor(context)
        if(through<0 || through>h.revision || old>h.revision) invalid()
        if(through<=old) return@transaction
        db.execute("INSERT OR IGNORE INTO event_replay_floor VALUES(?,0)",arrayOf(context))
        db.execute("UPDATE event_replay_floor SET through_revision=? WHERE context_id=?",arrayOf(through.toString(),context))
        db.execute("DELETE FROM event_outbox WHERE context_id=? AND revision<=?",arrayOf(context,through.toString()))
    }
}
