import Foundation

struct SettlementOrigin: Equatable {
    let context: String, transaction: String, provider: String, evidenceRef: String, action: String
    let sourceRevision: Int64
}
struct CompletionLease: Equatable {
    let job: String, owner: String, origin: SettlementOrigin
    let epoch: Int64, until: Int64
}
enum SettlementOutcome { case confirmed, definitelyNotSubmitted, uncertain }
struct SettlementPolicy {
    let maxAttempts: Int64, leaseMs: Int64, retryMs: Int64
}
/// Native-only; no store calls, timers or automatic retries. All writes are executor-confined.
/// revalidate must be a local native proof/authority check, never a Dart/network callback.
final class CompletionScheduler {
    private let db: SQLiteStorage
    private let revalidate: (SettlementOrigin) throws -> Bool
    init(_ db: SQLiteStorage,revalidate: @escaping (SettlementOrigin) throws -> Bool) { self.db=db; self.revalidate=revalidate }
    private func n(_ v: String?) throws -> Int64 { guard let v=v,let i=Int64(v),i>=0,i<=9_007_199_254_740_991 else { throw StorageFault.corrupt }; return i }
    private func check(_ ok: Bool) throws { guard ok else { throw StorageFault.constraint } }
    private func time(_ now: Int64,_ policy: SettlementPolicy) throws { try check(now>=0 && now<=9_007_199_254_740_991 && (1...32).contains(policy.maxAttempts) && (1...300_000).contains(policy.leaseMs) && (1...86_400_000).contains(policy.retryMs)) }
    private func origin(_ context: String,_ tx: String,_ action: String) throws -> SettlementOrigin {
        guard try db.rows("SELECT transaction_id FROM apple_ownership WHERE context_id=? AND transaction_id=? AND ownership='familyShared'",[context,tx],limit:1).isEmpty else { throw StorageFault.constraint }

        guard let r=try db.rows("SELECT provider,evidence_ref,source_revision,purchase_state,verification_state FROM transactions WHERE context_id=? AND id=?",[context,tx],limit:1).first,let provider=r[0],let ref=r[1],r[3]=="purchased",["locallyVerified","serverVerified"].contains(r[4] ?? "") else { throw StorageFault.constraint }
        _ = try EvidenceReference(wire:ref)
        let items=try db.rows("SELECT i.id,i.verified_kind,p.kind,p.delivery_policy FROM transaction_items i LEFT JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id LEFT JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id WHERE i.context_id=? AND i.transaction_id=?",[context,tx],limit:128)
        try check(!items.isEmpty)
        for item in items {
            guard let id=item[0],let kind=item[1],kind==item[2],!["unknown","platformExtension","rental"].contains(kind),["sdkManaged","applicationConfirmed","backendConfirmed"].contains(item[3] ?? ""), !(kind=="consumable" && item[3]=="sdkManaged") else { throw StorageFault.constraint }
            try check(try db.rows("SELECT 1 FROM transaction_items i JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_entitlements m ON m.product_definition_id=s.definition_id AND m.config_id=s.config_id AND m.context_id=s.context_id JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id AND e.config_id=m.config_id AND e.context_id=m.context_id WHERE i.id=? AND i.context_id=? AND NOT EXISTS (SELECT 1 FROM delivery_records d WHERE d.context_id=i.context_id AND d.item_id=i.id AND d.benefit_key=e.entitlement_key AND d.mapping_version=m.rule_version AND d.state='confirmed' AND d.quantity=i.quantity) LIMIT 1",[id,context],limit:1).isEmpty)
            if kind=="consumable" {
                try check(try db.rows("SELECT id FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='consumableUnits' AND state='confirmed' AND confirmation_ref IS NOT NULL",[context,id],limit:1).count==1)
            }
            try check(try db.rows("SELECT 1 FROM subscription_observations WHERE context_id=? AND item_id=? AND status='revoked' LIMIT 1",[context,id],limit:1).isEmpty)
            try check(try db.rows("SELECT stop_settlement FROM adjustment_observations WHERE context_id=? AND item_id=? ORDER BY source_version DESC LIMIT 1",[context,id],limit:1).first?[0] != "1")
            // All expected delivery intents must be materialized by the future delivery engine.
            let deliveries=try db.rows("SELECT d.state,d.benefit_key,d.quantity,i.quantity,d.confirmed_at FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id WHERE d.context_id=? AND d.item_id=?",[context,id],limit:128)
            try check(!deliveries.isEmpty && deliveries.allSatisfy { $0[0]=="confirmed" && $0[1] != "pendingPolicy" && $0[2]==$0[3] && $0[4] != nil })
        }
        let consumables=items.filter{$0[1]=="consumable"}.count
        try check(provider=="apple" ? action=="finish" : provider=="google" && (consumables==items.count ? action=="consume" : consumables==0 && action=="acknowledge"))
        let o=SettlementOrigin(context:context,transaction:tx,provider:provider,evidenceRef:ref,action:action,sourceRevision:try n(r[2])); try check(try revalidate(o)); return o
    }
    private func job(_ context: String,_ id: String) throws -> [String?] {
        guard let r=try db.rows("SELECT transaction_id,action,state,owner,lease_epoch,lease_until,attempts,next_attempt_at,deadline_at,last_error FROM completion_jobs WHERE context_id=? AND id=?",[context,id],limit:1).first else { throw StorageFault.constraint }; return r
    }
    private func set(_ context: String,_ id: String,_ tx: String,_ state: String,_ now: Int64,_ rev: Int64,_ error: String? = nil,_ next: Int64? = nil) throws {
        try db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,last_error=?,next_attempt_at=COALESCE(?,next_attempt_at) WHERE context_id=? AND id=?",[state,error,next.map(String.init),context,id])
        try notify(context,id,tx,state,now,rev)
    }
    private func notify(_ context: String,_ id: String,_ tx: String,_ state: String,_ now: Int64,_ rev: Int64) throws {
        try db.execute("UPDATE transactions SET completion_state=? WHERE context_id=? AND id=?",[state,context,tx])
        try db.execute("INSERT INTO event_outbox VALUES(?,?,?,'completionChanged',?,?,?)",[String(rev),UUID().uuidString.lowercased(),context,id,"{\"state\":\"\(state)\"}",String(now)])
    }
    private struct Existing: Error { let id: String }
    private struct NoWork: Error {}
    func request(context: String,transaction: String,action: String,now: Int64,deadline: Int64?) throws -> String {
        var id=""
        do { try LedgerRepository(db).write { rev in
            id = try enqueueInWrite(context:context,transaction:transaction,action:action,now:now,deadline:deadline,rev:rev)
        } } catch let e as Existing { return e.id }
        return id
    }
    // Caller owns the ledger write and its outbox revision.
    func enqueueInWrite(context: String,transaction: String,action: String,now: Int64,deadline: Int64?,rev:Int64) throws -> String {
        try check(now>=0 && now<=9_007_199_254_740_991 && (deadline.map{$0>=now && $0<=9_007_199_254_740_991} ?? true))
        var id=""
        if let existing=try db.rows("SELECT id,action FROM completion_jobs WHERE transaction_id=? AND context_id=?",[transaction,context],limit:1).first {
            guard existing[1]==action,let prior=existing[0] else { throw StorageFault.constraint }; throw Existing(id:prior)
        }
        guard try db.rows("SELECT id FROM transactions WHERE context_id=? AND id=? AND completion_state='notEligible'",[context,transaction],limit:1).count==1 else { throw StorageFault.constraint }
        _=try origin(context,transaction,action)
        id=UUID().uuidString.lowercased()
        try db.execute("INSERT INTO completion_jobs(id,context_id,transaction_id,action,state,next_attempt_at,deadline_at) VALUES(?,?,?,?,'ready',?,?)",[id,context,transaction,action,String(now),deadline.map(String.init)])
        try notify(context,id,transaction,"ready",now,rev)
        return id
    }
    /// One durable owner per transaction. Expiry means uncertain, NEVER automatic takeover.
    func claim(context: String,id: String,owner: String,now: Int64,policy: SettlementPolicy) throws -> CompletionLease? {
        try time(now,policy); try check(!owner.isEmpty && owner.utf8.count<=128 && !owner.contains("\0"))
        var lease: CompletionLease?
        do { try LedgerRepository(db).write { rev in
            let r=try job(context,id); guard let tx=r[0],let action=r[1] else { throw StorageFault.corrupt }
            if r[2]=="inFlight" {
                if now >= (try n(r[5])) { try set(context,id,tx,"uncertain",now,rev,"leaseExpired"); return }
                throw NoWork()
            }
            guard ["ready","retryableFailure"].contains(r[2] ?? "") else { throw NoWork() }
            let attempts=try n(r[6]), epoch=try n(r[4]); try check(epoch<9_007_199_254_740_991)
            if let d=r[8],now >= (try n(d)) { try set(context,id,tx,"deadlineAtRisk",now,rev,"deadlineReached"); return }
            guard now >= (try n(r[7])) else { throw NoWork() }
            if attempts>=policy.maxAttempts { try set(context,id,tx,"blocked",now,rev,"retryExhausted"); return }
            let o=try origin(context,tx,action), until=min(now+policy.leaseMs,try r[8].map{try n($0)} ?? 9_007_199_254_740_991)
            try check(until<=9_007_199_254_740_991)
            try db.execute("UPDATE completion_jobs SET state='inFlight',owner=?,lease_epoch=lease_epoch+1,lease_until=?,attempts=attempts+1,last_error=NULL WHERE context_id=? AND id=?",[owner,String(until),context,id])
            try notify(context,id,tx,"inFlight",now,rev); lease=CompletionLease(job:id,owner:owner,origin:o,epoch:epoch+1,until:until)
        } } catch is NoWork { return nil }
        return lease
    }
    private func live(_ l: CompletionLease,_ now: Int64) throws -> [String?] {
        let r=try job(l.origin.context,l.job)
        try check(now>=0)
        try check(r[0]==l.origin.transaction && r[1]==l.origin.action && r[2]=="inFlight" && r[3]==l.owner && (try n(r[4]))==l.epoch && (try n(r[5]))==l.until && now<l.until)
        try check(try origin(l.origin.context,l.origin.transaction,l.origin.action)==l.origin)
        return r
    }
    /// Adapter must additionally own the in-process flight and serialize the external call.
    func validateForDispatch(_ l: CompletionLease,now: Int64) throws {
        try db.transaction {
            let r=try live(l,now); try check(r[9] == nil)
            try db.execute("UPDATE completion_jobs SET last_error='dispatchReserved' WHERE context_id=? AND id=?",[l.origin.context,l.job])
        }
    }
    func due(context: String,now: Int64,limit: Int = 32) throws -> [String] {
        try check(now>=0 && (1...100).contains(limit))
        return try db.rows("SELECT id FROM completion_jobs WHERE context_id=? AND ((state IN ('ready','retryableFailure') AND (next_attempt_at<=? OR deadline_at<=?)) OR (state='inFlight' AND lease_until<=?)) ORDER BY next_attempt_at,id LIMIT ?",[context,String(now),String(now),String(now),String(limit)],limit:limit).compactMap{$0[0]}
    }
    func finish(_ l: CompletionLease,now: Int64,outcome: SettlementOutcome,policy: SettlementPolicy) throws {
        try time(now,policy)
        try LedgerRepository(db).write { rev in
            let r=try live(l,now), o=l.origin
            switch outcome {
            case .confirmed: try check(r[9]=="dispatchReserved"); try set(o.context,l.job,o.transaction,"completed",now,rev)
            case .uncertain: try set(o.context,l.job,o.transaction,"uncertain",now,rev,"submissionUnknown")
            case .definitelyNotSubmitted:
                if try n(r[6])>=policy.maxAttempts { try set(o.context,l.job,o.transaction,"blocked",now,rev,"retryExhausted") }
                else { let next=now+policy.retryMs; try check(next<=9_007_199_254_740_991); if let d=r[8],next >= (try n(d)) { try set(o.context,l.job,o.transaction,"deadlineAtRisk",now,rev,"deadlineAtRisk") } else { try set(o.context,l.job,o.transaction,"retryableFailure",now,rev,"notSubmitted",next) } }
            }
        }
    }
    /// Only a trusted, correlated store observation can settle an uncertain job. No auto re-dispatch.
    func reconcileCompleted(context: String,id: String,now: Int64,confirmed: (SettlementOrigin) throws -> Bool) throws {
        try check(now>=0 && now<=9_007_199_254_740_991)
        try LedgerRepository(db).write { rev in
            let r=try job(context,id); guard let tx=r[0],let action=r[1],["uncertain","deadlineAtRisk","blocked"].contains(r[2] ?? "") else { throw StorageFault.constraint }
            let o=try origin(context,tx,action); try check(try confirmed(o)); try set(context,id,tx,"completed",now,rev)
        }
    }
}
