import Foundation

/// Internal only. Scope is supplied by trusted native integration, never Dart.
struct ConsumableScope { let context: String, subject: String, config: String }
struct ConsumableIntent: Equatable {
    let id: String, key: String, item: String, transaction: String
    let quantity: Int64
    let state: String
    let confirmedUnits: Int64
}
/// Host/backend must atomically persist benefit and key before confirming. This is NOT a wallet.
/// authorizeNew must establish fresh checkout provenance or authoritative not-yet-delivered history;
/// verify must revalidate protected native evidence. Neither may call network or Dart under SQL lock.
final class ConsumableDelivery {
    private let db: SQLiteStorage, scope: ConsumableScope
    private let verify: (ConsumableIntent,String,Int64) throws -> Bool
    init(_ db: SQLiteStorage, scope: ConsumableScope, verify: @escaping (ConsumableIntent,String,Int64) throws -> Bool) { self.db=db; self.scope=scope; self.verify=verify }
    private static let select = "SELECT d.id,d.idempotency_key,d.quantity,d.state,d.confirmation_ref,i.id,t.id,t.evidence_ref,t.source_revision,t.purchase_state,t.verification_state,t.completion_state,i.quantity FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id JOIN contexts c ON c.id=d.context_id JOIN config_revisions f ON f.id=s.config_id AND f.context_id=c.id AND f.hash=c.config_hash WHERE d.context_id=? AND c.subject_ref=? AND s.config_id=? AND i.verified_kind='consumable' AND p.kind='consumable' AND p.delivery_policy IN ('applicationConfirmed','backendConfirmed') AND s.provider=t.provider AND NOT EXISTS (SELECT 1 FROM product_entitlements m WHERE m.context_id=p.context_id AND m.config_id=p.config_id AND m.product_definition_id=p.id)"
    private var args: [String] { [scope.context,scope.subject,scope.config] }
    private struct Unchanged: Error { let intent: ConsumableIntent }
    private func check(_ condition: Bool) throws { if !condition { throw StorageFault.constraint } }
    private func row(_ id: String) throws -> [String?] {
        guard let r=try db.rows(Self.select+" AND d.id=?",args+[id],limit:1).first else { throw StorageFault.constraint }; return r
    }
    private func intent(_ r: [String?]) throws -> ConsumableIntent {
        guard let id=r[0],let key=r[1],let q=Int64(r[2] ?? ""), (1...2147483647).contains(q),r[2]==r[12],let item=r[5],let tx=r[6] else { throw StorageFault.constraint }
        var units: Int64 = r[3]=="confirmed" ? q : 0
        if r[3]=="awaiting", let marker=r[4] {
            let fields=marker.split(separator:":",omittingEmptySubsequences:false)
            guard fields.count==3, fields[0]=="partial",let n=Int64(fields[1]),String(n)==fields[1],
                  n>0,n<q,fields[2].utf8.count==64,fields[2].utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)})
                else { throw StorageFault.corrupt }
            units=n
        }
        return ConsumableIntent(id:id,key:key,item:item,transaction:tx,quantity:q,state:r[3] ?? "unknown",confirmedUnits:units)
    }
    private func eligible(_ r: [String?],_ i: ConsumableIntent) throws {
        guard r[9]=="purchased",["locallyVerified","serverVerified"].contains(r[10] ?? ""),r[11]=="notEligible",let proof=r[7],let rev=Int64(r[8] ?? "") else { throw StorageFault.constraint }
        try check(try db.rows("SELECT 1 FROM adjustment_observations WHERE context_id=? AND item_id=? LIMIT 1",[scope.context,i.item],limit:1).isEmpty)
        _=try EvidenceReference(wire:proof); try check(try verify(i,proof,rev))
    }
    private func benefit(_ id: String) throws -> String? { try db.rows("SELECT benefit_key FROM delivery_records WHERE id=?",[id],limit:1).first?[0] }
    private func emit(_ i: ConsumableIntent,_ state: String,_ now: Int64,_ rev: Int64) throws {
        try db.execute("INSERT INTO event_outbox VALUES(?,?,?,'deliveryChanged',?,?,?)",[String(rev),UUID().uuidString.lowercased(),scope.context,i.id,"{\"state\":\"\(state)\"}",String(now)])
    }
    func authorize(id: String, now: Int64, authorizeNew: (ConsumableIntent) throws -> Bool) throws -> ConsumableIntent {
        try check(now>=0); var result: ConsumableIntent?
        do { try LedgerRepository(db).write { rev in
            let r=try row(id), i=try intent(r)
            let benefit=try benefit(id)
            if benefit=="consumableUnits" && ["awaiting","confirmed"].contains(r[3] ?? "") { if i.state=="awaiting" { try eligible(r,i) }; throw Unchanged(intent:i) }
            try check(benefit=="consumableUnits" && r[3]=="unknown")
            try eligible(r,i); try check(try authorizeNew(i))
            try db.execute("UPDATE delivery_records SET state='awaiting' WHERE id=? AND context_id=?",[id,scope.context]); try emit(i,"awaiting",now,rev); result=try intent(row(id))
        } } catch let e as Unchanged { return e.intent }
        guard let result=result else { throw StorageFault.corrupt }; return result
    }
    func pendingDeliveries(after: String = "",limit: Int = 32) throws -> [ConsumableIntent] {
        try check((1...100).contains(limit))
        return try db.rows(Self.select+" AND d.benefit_key='consumableUnits' AND d.state='awaiting' AND t.purchase_state='purchased' AND t.completion_state='notEligible' AND NOT EXISTS(SELECT 1 FROM adjustment_observations a WHERE a.context_id=d.context_id AND a.item_id=d.item_id) AND d.id>? ORDER BY d.id LIMIT ?",args+[after,String(limit)],limit:limit).map { r in let i=try intent(r); try eligible(r,i); return i }
    }
    // Cumulative progress stays awaiting. Only the full receipt authorizes completion.
    func confirmProgress(id:String,key:String,units:Int64,digest:String,now:Int64) throws -> ConsumableIntent {
        try check(now>=0 && digest.utf8.count==64 && digest.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)})
        var result:ConsumableIntent?
        do { try LedgerRepository(db).write { rev in
            let r=try row(id), i=try intent(r)
            try check(i.key==key && i.state=="awaiting" && (try benefit(id))=="consumableUnits")
            try eligible(r,i)
            try check(units>0 && units<i.quantity && units>=i.confirmedUnits)
            let marker="partial:\(units):\(digest)"
            if units==i.confirmedUnits { try check(r[4]==marker); throw Unchanged(intent:i) }
            try db.execute("UPDATE delivery_records SET confirmation_ref=? WHERE context_id=? AND id=?",[marker,scope.context,id])
            try emit(i,"awaiting",now,rev)
            result=try intent(row(id))
        } } catch let e as Unchanged { return e.intent }
        guard let result=result else {throw StorageFault.corrupt}
        return result
    }
    func confirmDelivery(id: String,key: String,quantity: Int64,confirmationDigest: String,now: Int64) throws -> ConsumableIntent {
        try check(now>=0 && confirmationDigest.utf8.count==64 && confirmationDigest.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)})
        var result: ConsumableIntent?
        do { try LedgerRepository(db).write { rev in
            let r=try row(id), i=try intent(r)
            try check(i.key==key && i.quantity==quantity && (try benefit(id))=="consumableUnits")
            if r[3]=="confirmed" { try check(r[4]==confirmationDigest); throw Unchanged(intent:i) }
            try check(r[3]=="awaiting"); try eligible(r,i)
            try db.execute("UPDATE delivery_records SET state='confirmed',confirmed_at=?,confirmation_ref=? WHERE id=? AND context_id=?",[String(now),confirmationDigest,id,scope.context]); try emit(i,"confirmed",now,rev); result=try intent(row(id))
        } } catch let e as Unchanged { return e.intent }
        guard let result=result else { throw StorageFault.corrupt }; return result
    }
}
