import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Canonical identity excludes subject. Lengths are UTF-8 byte counts, not UTF-16 units.
enum LedgerIdentity {
    static func canonical(provider: String, appId: String, environment: String, storeId: String) throws -> Data {
        guard ["apple", "google"].contains(provider), ["production", "test", "xcode"].contains(environment),
              environment != "xcode" || provider == "apple",
              !appId.isEmpty, !storeId.isEmpty, appId.utf8.count <= 512, storeId.utf8.count <= 16384 else { throw StorageFault.constraint }
        var bytes = Data("psdk-store-identity-v1|".utf8)
        for part in [provider, appId, environment, storeId] { bytes.append(contentsOf: "\(part.utf8.count):".utf8); bytes.append(contentsOf: part.utf8) }
        return bytes
    }
    #if canImport(CryptoKit)
    static func digest(provider: String, appId: String, environment: String, storeId: String) throws -> String {
        let data = try canonical(provider: provider, appId: appId, environment: environment, storeId: storeId)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    #endif
}

struct LedgerHistoryCursor: Equatable {
    let ledgerId: String, contextId: String
    let snapshotRevision: Int64, afterRevision: Int64
    let afterId: String
}
struct LedgerHistoryEntry: Equatable {
    let id: String, transactionId: String?, source: String, status: String, revision: Int64
}
struct LedgerHistoryPage {
    let entries: [LedgerHistoryEntry]
    let snapshotRevision: Int64
    let next: LedgerHistoryCursor?
}

/// Internal persistence primitives. Execute only on SQLiteStorage.perform's serial executor.
/// No method grants ownership or authorizes completion. Later reducers use one atomic write.
final class LedgerRepository {
    private let db: SQLiteStorage
    init(_ db: SQLiteStorage) { self.db = db }
    private func text(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 512, !value.contains("\0") else { throw StorageFault.constraint }
    }
    private func digest(_ value: String) throws {
        guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw StorageFault.constraint }
    }
    func currentRevision() throws -> Int64 {
        guard let revision = Int64(try db.scalar("SELECT value FROM sdk_meta WHERE key='revision'")), revision >= 0 else { throw StorageFault.corrupt }; return revision
    }
    /// Allocate a single revision and commit all effects atomically. Internal reducer seam only.
    func write(_ body: (Int64) throws -> Void) throws {
        try db.transaction {
            let current = try currentRevision(); guard current < 9_007_199_254_740_991 else { throw StorageFault.constraint }
            let next = current + 1
            try db.execute("UPDATE sdk_meta SET value=? WHERE key='revision'", [String(next)])
            try body(next)
        }
    }
    func createContext(id: String, appId: String, provider: String, environment: String, subjectRef: String, configDigest: String, now: Int64) throws {
        for value in [id, appId, subjectRef] { try text(value) }; try digest(configDigest)
        guard now >= 0 else { throw StorageFault.constraint }
        try write { _ in try db.execute("INSERT INTO contexts(id,app_id,provider,environment,subject_ref,config_hash,epoch,created_at) VALUES(?,?,?,?,?,?,1,?)", [id,appId,provider,environment,subjectRef,configDigest,String(now)]) }
    }
    /// Record an unverified transaction and initial observation; duplicate identities fail atomically.
    /// Digest must originate from the native evidence boundary, never from an app-facing API.
    func recordObserved(id: String, contextId: String, identityDigest: String, observationId: String, eventDigest: String, now: Int64) throws {
        for v in [id,contextId,observationId] { try text(v) }; try digest(identityDigest); try digest(eventDigest)
        guard now >= 0 else { throw StorageFault.constraint }
        try write { revision in
            let context = try db.rows("SELECT app_id,provider,environment FROM contexts WHERE id=?", [contextId], limit: 1)
            guard let row = context.first else { throw StorageFault.constraint }
            try db.execute("INSERT INTO transactions(id,context_id,app_id,provider,environment,store_identity_digest,purchase_state,verification_state,completion_state,source_revision,observed_at,created_revision) VALUES(?,?,?,?,?,?,'observed','pending','notEligible',0,?,?)", [id,contextId,row[0],row[1],row[2],identityDigest,String(now),String(revision)])
            try db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,status,observed_at,source_version,created_revision) VALUES(?,?,?,'nativeStore',?,'pending',?,0,?)", [observationId,contextId,id,eventDigest,String(now),String(revision)])
        }
    }
    func addObservedItem(id: String, contextId: String, transactionId: String, identityDigest: String, quantity: Int) throws {
        for v in [id,contextId,transactionId] { try text(v) }; try digest(identityDigest)
        guard (1...2147483647).contains(quantity) else { throw StorageFault.constraint }
        try write { _ in try db.execute("INSERT INTO transaction_items(id,context_id,transaction_id,item_identity_digest,quantity,verified_kind) VALUES(?,?,?,?,?,'unknown')", [id,contextId,transactionId,identityDigest,String(quantity)]) }
    }
    /// Append-only observation history, not a current-state or store-authoritative history.
    func history(contextId: String, limit: Int, cursor: LedgerHistoryCursor? = nil) throws -> LedgerHistoryPage {
        try text(contextId); guard (1...100).contains(limit) else { throw StorageFault.constraint }
        let ledgerId = try db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")
        let current = try currentRevision()
        guard try db.rows("SELECT id FROM contexts WHERE id=?", [contextId], limit: 1).count == 1 else { throw StorageFault.constraint }
        let snapshot = cursor?.snapshotRevision ?? current, after = cursor?.afterRevision ?? 0, afterId = cursor?.afterId ?? ""
        if let c = cursor {
            try text(c.afterId)
            guard c.ledgerId == ledgerId, c.contextId == contextId, after > 0, after <= snapshot, snapshot <= current else { throw StorageFault.constraint }
            guard try db.rows("SELECT id FROM observations WHERE context_id=? AND created_revision=? AND id=?", [contextId,String(after),afterId], limit: 1).count == 1 else { throw StorageFault.constraint }
        }
        let rows = try db.rows("SELECT id,transaction_id,source,status,created_revision FROM observations WHERE context_id=? AND created_revision<=? AND created_revision>=? AND (created_revision>? OR (created_revision=? AND id>?)) ORDER BY created_revision,id LIMIT ?", [contextId,String(snapshot),String(after),String(after),String(after),afterId,String(limit+1)], limit: limit+1)
        let entries = try rows.prefix(limit).map { row -> LedgerHistoryEntry in
            guard let id=row[0], let source=row[2], let status=row[3], let raw=row[4], let revision=Int64(raw) else { throw StorageFault.corrupt }
            return LedgerHistoryEntry(id:id,transactionId:row[1],source:source,status:status,revision:revision)
        }
        let next = rows.count > limit ? entries.last.map { LedgerHistoryCursor(ledgerId: ledgerId, contextId: contextId, snapshotRevision: snapshot, afterRevision: $0.revision, afterId: $0.id) } : nil
        return LedgerHistoryPage(entries: entries, snapshotRevision: snapshot, next: next)
    }
}
