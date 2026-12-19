import Foundation

private let scopeSQL = """
SELECT id FROM contexts WHERE id=? AND app_id=? AND provider=? AND environment=? AND subject_ref=? AND config_hash=? AND epoch=?
"""
private let workSQL = """
SELECT t.id FROM transactions t JOIN transaction_items i ON i.context_id=t.context_id AND i.transaction_id=t.id
JOIN delivery_records d ON d.item_id=i.id AND d.context_id=i.context_id
WHERE t.context_id=? AND t.id>? AND t.completion_state='notEligible' AND t.purchase_state='purchased'
AND t.verification_state='locallyVerified' AND i.verified_kind='nonConsumable' AND d.state='unknown' AND d.benefit_key='pendingPolicy'
ORDER BY t.id LIMIT ?
"""
private let originSQL = """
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
private let mapSQL = """
SELECT e.entitlement_key,m.rule_version,m.rule_json,e.aggregation_policy
FROM product_entitlements m JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id
AND e.config_id=m.config_id AND e.context_id=m.context_id
WHERE m.context_id=? AND m.config_id=? AND m.product_definition_id=? ORDER BY e.entitlement_key LIMIT 129
"""
private let markerSQL = """
SELECT id FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='pendingPolicy' AND state='unknown' AND quantity=1
"""
private let removeSQL = """
DELETE FROM delivery_records WHERE context_id=? AND id=? AND state='unknown'
"""
private let startSQL = """
UPDATE transaction_items SET effective_from=? WHERE context_id=? AND id=? AND effective_from IS NULL
"""
private let insertSQL = """
INSERT INTO delivery_records(id,context_id,item_id,benefit_key,quantity,state,idempotency_key,mapping_version,created_at,confirmed_at)
VALUES(?,?,?,?,1,?,?,?,?,?)
"""
private let eventSQL = """
INSERT INTO event_outbox VALUES(?,?,?,?,?,'{}',?)
"""
private let pendingSQL = """
SELECT d.id,d.idempotency_key,d.benefit_key,i.transaction_id FROM delivery_records d
JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
WHERE d.context_id=? AND d.state='awaiting' AND i.verified_kind='nonConsumable' AND t.purchase_state='purchased'
AND t.verification_state='locallyVerified' AND t.completion_state='notEligible' AND d.id>? ORDER BY d.id LIMIT ?
"""
private let receiptSQL = """
SELECT i.transaction_id,d.state,d.confirmation_ref,d.item_id FROM delivery_records d
JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
WHERE d.context_id=? AND d.id=? AND d.idempotency_key=? AND i.verified_kind='nonConsumable'
"""
private let confirmSQL = """
UPDATE delivery_records SET state='confirmed',confirmed_at=?,confirmation_ref=? WHERE context_id=? AND id=? AND state='awaiting'
"""
private let allSQL = """
SELECT id,state,benefit_key,mapping_version FROM delivery_records WHERE context_id=? AND item_id=? ORDER BY benefit_key LIMIT 129
"""

struct PermanentDelivery {
    let id: String, key: String, benefit: String, transaction: String
    let revision: Int64
}

/// Confined to SQLiteStorage.perform. The native resolver supplies the live
/// scope and proof verifier. Neither may be derived from a wire command.
final class LedgerPipeline {
    private let db: SQLiteStorage, scope: ObservedHistoryScope, policy: GrantPolicy
    private let verify: (SettlementOrigin) throws -> Bool
    private let engine: EntitlementEngine, queue: CompletionScheduler
    private var context: String { scope.context }
    private var repo: LedgerRepository { LedgerRepository(db) }

    init(db: SQLiteStorage, scope: ObservedHistoryScope, mode: String, policy: GrantPolicy,
         verify: @escaping (SettlementOrigin) throws -> Bool) throws {
        guard mode == "local", scope.provider == "apple", policy.namedMappings else { throw StorageFault.constraint }
        self.db=db; self.scope=scope; self.policy=policy; self.verify=verify
        queue=CompletionScheduler(db,revalidate:verify)
        engine=EntitlementEngine(db:db,revalidate:{ o in
            try verify(SettlementOrigin(context:o.context,transaction:o.transaction,provider:"apple",
                evidenceRef:o.evidenceRef,action:"finish",sourceRevision:o.sourceVersion))
        })
    }

    func observer(clock:@escaping () -> GrantTime) -> (String) throws -> Void {
        { tx in try self.advance(tx,time:clock()) }
    }

    private func active() throws {
        guard scope.epoch > 0, try db.rows(scopeSQL,[context,scope.app,scope.provider,scope.environment,
            scope.subject,scope.config,String(scope.epoch)],limit:1).count == 1 else { throw StorageFault.constraint }
    }

    func entitlement(_ key:String, time:GrantTime) throws -> GrantRead {
        try active()
        return try engine.refresh(context:context,key:key,policy:policy,time:time)
    }
    func ownership(_ product:String, time:GrantTime) throws -> GrantValue {
        try active()
        return try engine.productOwnership(context:context,storeProduct:product,policy:policy,time:time)
    }
    func snapshot() throws -> LedgerSnapshot {
        try active()
        return try EventRepository(db).snapshot(context:context)
    }
    func replay(_ cursor:ReplayCursor, limit:Int) throws -> ReplayPage {
        try active()
        return try EventRepository(db).replay(context:context,after:cursor,limit:limit)
    }
    func history(_ cursor:ObservedHistoryCursor? = nil, limit:Int) throws -> ObservedHistoryPage {
        try ObservedHistory(db).read(scope,limit:limit,cursor:cursor)
    }

    private struct Plan {
        let item:String, managed:Bool, start:String
        let benefits:[(String,String)]
    }
    private func plan(_ tx:String, at time:GrantTime) throws -> Plan {
        guard let r=try db.rows(originSQL,[context,tx,scope.config,scope.app,scope.provider,scope.environment],limit:1).first,
              let item=r[0], let ref=r[2], let version=Int64(r[3] ?? ""), let start=r[4],
              let product=r[5], let config=r[6],
              let observed=Int64(r[7] ?? ""), let high=Int64(r[8] ?? ""), let purchase=Int64(start),
              time.trusted, purchase >= 0, purchase <= observed, time.now >= observed, time.now >= high,
              time.now <= 9_007_199_254_740_991, policy.maxAgeMs > 0,
              policy.mode == .preserveVerifiedPerpetual || time.now-observed < policy.maxAgeMs,
              try verify(SettlementOrigin(context:context,transaction:tx,provider:"apple",evidenceRef:ref,
                                          action:"finish",sourceRevision:version)) else { throw StorageFault.constraint }
        let rows=try db.rows(mapSQL,[context,config,product],limit:129)
        guard (1...128).contains(rows.count) else { throw StorageFault.constraint }
        let benefits=try rows.map { row -> (String,String) in
            guard let key=row[0], !key.isEmpty, key != "pendingPolicy", let version=row[1],
                  row[2]=="{}", row[3]=="any" else { throw StorageFault.constraint }
            return (key,version)
        }
        return Plan(item:item,managed:r[1]=="sdkManaged",start:start,benefits:benefits)
    }
    private func emit(_ id:String,_ type:String,_ rev:Int64,_ now:Int64) throws {
        try db.execute(eventSQL,[String(rev),UUID().uuidString.lowercased(),context,type,id,String(now)])
    }

    // The reducer commit is the recovery checkpoint. All effects after that
    // checkpoint share a revision, including the final settlement intent.
    func advance(_ tx:String, time:GrantTime) throws {
        try active()
        guard time.trusted, time.now >= 0, time.now <= 9_007_199_254_740_991 else { throw StorageFault.constraint }
        guard try db.rows("SELECT 1 FROM transaction_items i JOIN delivery_records d ON d.item_id=i.id JOIN transactions t ON t.id=i.transaction_id WHERE i.context_id=? AND i.transaction_id=? AND i.verified_kind='nonConsumable' AND d.state='unknown' AND d.benefit_key='pendingPolicy' AND t.purchase_state='purchased' AND t.completion_state='notEligible'",[context,tx],limit:1).first != nil else { return }
        try repo.write { rev in
            let p=try plan(tx,at:time)
            guard let marker=try db.rows(markerSQL,[context,p.item],limit:1).first?[0] else { throw StorageFault.constraint }
            try db.execute(startSQL,[p.start,context,p.item])
            try db.execute(removeSQL,[context,marker])
            let now=String(time.now)
            for (key,version) in p.benefits {
                let id=UUID().uuidString.lowercased()
                let token=(UUID().uuidString+UUID().uuidString).replacingOccurrences(of:"-",with:"").lowercased()
                try db.execute(insertSQL,[id,context,p.item,key,p.managed ? "confirmed":"awaiting",token,version,now,p.managed ? now:nil])
                try emit(id,p.managed ? "deliveryChanged":"deliveryRequested",rev,time.now)
            }
            try project(tx,p,time,rev)
        }
    }

    private func project(_ tx:String,_ p:Plan,_ time:GrantTime,_ rev:Int64) throws {
        let rows=try db.rows(allSQL,[context,p.item],limit:129)
        guard rows.count==p.benefits.count else { throw StorageFault.constraint }
        for (r,b) in zip(rows,p.benefits) {
            guard r[2]==b.0, r[3]==b.1, r[1]=="confirmed" || r[1]=="awaiting" else { throw StorageFault.constraint }
        }
        guard rows.allSatisfy({$0[1]=="confirmed"}) else { return }
        for r in rows {
            guard let id=r[0] else { throw StorageFault.corrupt }
            try engine.projectInWrite(context:context,delivery:id,policy:policy,time:time,revision:rev)
        }
        _=try queue.enqueueInWrite(context:context,transaction:tx,action:"finish",now:time.now,deadline:nil,rev:rev)
    }

    func pending(after:String = "", limit:Int, time:GrantTime) throws -> [PermanentDelivery] {
        try active()
        guard (1...100).contains(limit) else { throw StorageFault.constraint }
        let revision=try repo.currentRevision()
        return try db.rows(pendingSQL,[context,after,String(limit)],limit:limit).map { r in
            guard let id=r[0], let key=r[1], let benefit=r[2], let tx=r[3], try !plan(tx,at:time).managed else { throw StorageFault.constraint }
            return PermanentDelivery(id:id,key:key,benefit:benefit,transaction:tx,revision:revision)
        }
    }

    func confirm(_ delivery:PermanentDelivery, receipt:String, time:GrantTime) throws {
        try active()
        guard time.trusted, time.now >= 0, time.now <= 9_007_199_254_740_991,
              (1...128).contains(receipt.utf8.count), !receipt.contains("\0"),
              let r=try db.rows(receiptSQL,[context,delivery.id,delivery.key],limit:1).first,
              let tx=r[0], tx==delivery.transaction else { throw StorageFault.constraint }
        if r[1]=="confirmed", r[2]==receipt { return }
        try repo.write { rev in
            let p=try plan(tx,at:time)
            guard !p.managed, p.item==r[3], r[1]=="awaiting", delivery.revision==rev-1 else { throw StorageFault.constraint }
            try db.execute(confirmSQL,[String(time.now),receipt,context,delivery.id])
            try emit(delivery.id,"deliveryChanged",rev,time.now)
            try project(tx,p,time,rev)
        }
    }

    func recover(after:String = "", limit:Int, time:GrantTime) throws -> [String] {
        try active()
        guard (1...100).contains(limit) else { throw StorageFault.constraint }
        let ids=try db.rows(workSQL,[context,after,String(limit)],limit:limit).compactMap{$0[0]}
        for id in ids { try advance(id,time:time) }
        return ids
    }
}
