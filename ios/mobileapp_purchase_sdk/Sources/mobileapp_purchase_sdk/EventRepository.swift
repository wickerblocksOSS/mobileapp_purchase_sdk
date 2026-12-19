import Foundation

/// Durable cursor: nil eventId means the entire revision has been consumed.
struct ReplayCursor: Equatable {
    let ledgerId: String, contextId: String
    let revision: Int64
    let eventId: String?
}
struct LedgerEvent: Equatable {
    let id: String, type: String, entity: String
    let revision: Int64, timestamp: Int64
}
struct ReplayPage {
    let events: [LedgerEvent], next: ReplayCursor, hasMore: Bool, resyncRequired: Bool
}
struct LedgerSnapshot {
    let cursor: ReplayCursor
    // Cached read model only, never authoritative proof or access authorization.
    let transactions: [[String?]], entitlements: [[String?]], deliveries: [[String?]], checkouts: [[String?]], recovery: [[String?]]
}
/// Executor-only, trusted context supplied by native engine, not a raw channel argument.
final class EventRepository {
    private let db: SQLiteStorage
    init(_ db: SQLiteStorage) { self.db = db }
    private func head(_ context: String) throws -> ReplayCursor {
        guard !context.isEmpty, context.utf8.count <= 512,
              try db.rows("SELECT id FROM contexts WHERE id=?", [context], limit: 1).count == 1 else { throw StorageFault.constraint }
        return ReplayCursor(ledgerId: try db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'"), contextId: context, revision: try LedgerRepository(db).currentRevision(), eventId: nil)
    }
    private func floor(_ context: String) throws -> Int64 {
        let rows = try db.rows("SELECT through_revision FROM event_replay_floor WHERE context_id=?", [context], limit: 1)
        guard let row = rows.first else { return 0 }
        guard let value = Int64(row[0] ?? ""), value >= 0 else { throw StorageFault.corrupt }; return value
    }
    func replay(context: String, after: ReplayCursor, limit: Int = 32) throws -> ReplayPage {
        guard (1...32).contains(limit) else { throw StorageFault.constraint }
        var result: ReplayPage?
        try db.transaction {
            let h = try head(context), f = try floor(context)
            guard f <= h.revision else { throw StorageFault.corrupt }
            guard after.contextId == context, after.revision >= 0 else { throw StorageFault.constraint }
            if after.ledgerId != h.ledgerId || after.revision > h.revision || after.revision < f || (after.revision == f && after.eventId != nil) {
                result = ReplayPage(events: [], next: h, hasMore: false, resyncRequired: true); return
            }
            if let id = after.eventId {
                guard !id.isEmpty, id.utf8.count <= 128 else { throw StorageFault.constraint }
                guard try db.rows("SELECT event_id FROM event_outbox WHERE context_id=? AND revision=? AND event_id=?", [context,String(after.revision),id], limit: 1).count == 1 else {
                    result = ReplayPage(events: [], next: h, hasMore: false, resyncRequired: true); return
                }
            }
            let r = String(after.revision)
            let rows = try db.rows("SELECT event_id,type,entity_ref,revision,created_at FROM event_outbox WHERE context_id=? AND revision<=? AND (revision>? OR (revision=? AND ?='1' AND event_id>?)) ORDER BY revision,event_id LIMIT ?", [context,String(h.revision),r,r,after.eventId == nil ? "0" : "1",after.eventId ?? "",String(limit+1)], limit: limit+1)
            let events = try rows.prefix(limit).map { row -> LedgerEvent in
                guard let id = row[0], let type = row[1], let entity = row[2], let revision = Int64(row[3] ?? ""), let timestamp = Int64(row[4] ?? ""), timestamp >= 0 else { throw StorageFault.corrupt }
                // Do not export arbitrary payload_json or proof-bearing columns. Known event types are invalidations.
                guard id.utf8.count <= 128, entity.utf8.count <= 512, !id.isEmpty, !entity.isEmpty else { throw StorageFault.corrupt }
                let known = ["transactionObservation","entitlementChanged","checkoutChanged","verificationChanged","deliveryRequested","deliveryChanged","completionChanged","subscriptionChanged","adjustmentRequested","adjustmentChanged","recoveryChanged","reconciliationChanged","diagnostic"]
                return LedgerEvent(id:id,type:known.contains(type) ? type : "unknown",entity:known.contains(type) ? entity : "unknown",revision:revision,timestamp:timestamp)
            }
            let more = rows.count > limit
            let next = more ? ReplayCursor(ledgerId:h.ledgerId,contextId:context,revision:events.last!.revision,eventId:events.last!.id) : h
            result = ReplayPage(events:events,next:next,hasMore:more,resyncRequired:false)
        }
        guard let result = result else { throw StorageFault.corrupt }; return result
    }
    /// All rows and revision are read in one transaction. Fail rather than silently truncate.
    func snapshot(context: String, limit: Int = 100) throws -> LedgerSnapshot {
        guard (1...100).contains(limit) else { throw StorageFault.constraint }
        var result: LedgerSnapshot?
        try db.transaction {
            let h = try head(context)
            func read(_ sql: String) throws -> [[String?]] {
                let rows = try db.rows(sql,[context,String(limit+1)],limit:limit+1)
                guard rows.count <= limit else { throw StorageFault.constraint }; return rows
            }
            result = try LedgerSnapshot(cursor:h,
                transactions:read("SELECT id,purchase_state,verification_state,completion_state FROM transactions WHERE context_id=? ORDER BY id LIMIT ?"),
                entitlements:read("SELECT entitlement_key,status,freshness,valid_until FROM entitlements WHERE context_id=? ORDER BY entitlement_key LIMIT ?"),
                deliveries:read("SELECT id,state,quantity FROM delivery_records WHERE context_id=? ORDER BY id LIMIT ?"),
                checkouts:read("SELECT id,state FROM checkout_attempts WHERE context_id=? ORDER BY id LIMIT ?"),
                recovery:read("SELECT id,kind,state FROM reconciliation_jobs WHERE context_id=? ORDER BY id LIMIT ?"))
        }
        guard let result = result else { throw StorageFault.corrupt }; return result
    }
    /// Internal explicit retention operation. Entire revisions only; no UI acknowledgement dependency.
    func prune(context: String, through: Int64) throws {
        try db.transaction {
            let h = try head(context), old = try floor(context)
            guard through >= 0, through <= h.revision, old <= h.revision else { throw StorageFault.constraint }
            if through <= old { return }
            try db.execute("INSERT OR IGNORE INTO event_replay_floor VALUES(?,0)",[context])
            try db.execute("UPDATE event_replay_floor SET through_revision=? WHERE context_id=?",[String(through),context])
            try db.execute("DELETE FROM event_outbox WHERE context_id=? AND revision<=?",[context,String(through)])
        }
    }
}
