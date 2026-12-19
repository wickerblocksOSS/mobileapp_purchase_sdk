import Foundation

/// Native-only input from a trusted account resolver, NOT an authentication mechanism.
struct ObservedHistoryScope: Equatable {
    let context: String, app: String, provider: String, environment: String, subject: String, config: String
    let epoch: Int64
}
struct ObservedHistoryCursor {
    let scope: ObservedHistoryScope
    let position: LedgerHistoryCursor
}
struct ObservedHistoryPage {
    let entries: [LedgerHistoryEntry]
    let snapshotRevision: Int64
    let next: ObservedHistoryCursor?
    var source: String { "locallyObserved" }
    var coverage: String { "partial" }
}
/// Observation history is immutable, not a snapshot of current mutable transactions.
/// No proof, token, account, SKU or evidence reference in the returned entries.
final class ObservedHistory {
    private let db: SQLiteStorage
    init(_ db: SQLiteStorage) { self.db = db }
    func read(_ scope: ObservedHistoryScope, limit: Int, cursor: ObservedHistoryCursor? = nil) throws -> ObservedHistoryPage {
        var output: ObservedHistoryPage?
        try db.transaction {
            guard scope.epoch > 0, cursor == nil || cursor?.scope == scope,
                  try db.rows("SELECT id FROM contexts WHERE id=? AND app_id=? AND provider=? AND environment=? AND subject_ref=? AND config_hash=? AND epoch=?", [scope.context,scope.app,scope.provider,scope.environment,scope.subject,scope.config,String(scope.epoch)], limit: 1).count == 1 else { throw StorageFault.constraint }
            let page = try LedgerRepository(db).history(contextId: scope.context, limit: limit, cursor: cursor?.position)
            let entries = page.entries.map { row in
                LedgerHistoryEntry(id: row.id, transactionId: row.transactionId,
                    source: ["nativeStore", "server", "migration", "host", "checkoutResolution", "appleSubscription"].contains(row.source) ? row.source : "unknown", status: row.status, revision: row.revision)
        }
        output = ObservedHistoryPage(entries: entries, snapshotRevision: page.snapshotRevision,
                                   next: page.next.map { ObservedHistoryCursor(scope: scope, position: $0) })
        }
        guard let output = output else { throw StorageFault.corrupt }
        return output
    }
}
