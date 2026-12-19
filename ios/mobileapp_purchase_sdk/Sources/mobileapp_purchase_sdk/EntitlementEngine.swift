import Foundation

// All timestamps are UTC milliseconds. Policies are explicit, internal and provisional.
enum GrantOfflinePolicy: String { case requireFresh, preserveVerifiedPerpetual, boundedTerm }
struct GrantPolicy: Equatable {
    let mode: GrantOfflinePolicy
    let maxAgeMs: Int64
    let namedMappings: Bool
    // No production caller supplies complete coverage until reconciliation is implemented.
    let completeCoverage: Bool
}
struct GrantTime: Equatable { let now: Int64; let trusted: Bool }
struct GrantValue: Equatable {
    let status: String, freshness: String, reason: String
    let until: Int64?
}
struct GrantFact {
    let status: String, authority: String, kind: String, purchase: String, verification: String
    let start: Int64, end: Int64?, revoked: Int64?, verifiedAt: Int64
    let confirmed: Bool, proofValid: Bool
}
enum GrantProjection {
    static let unknown = GrantValue(status: "unknown", freshness: "unknown", reason: "revalidationRequired", until: nil)
    static func evaluate(_ g: GrantFact, policy: GrantPolicy, time: GrantTime) -> GrantValue {
        func value(_ status: String, _ freshness: String, _ reason: String, _ end: Int64? = nil) -> GrantValue { GrantValue(status:status,freshness:freshness,reason:reason,until:end) }
        if g.revoked != nil || g.status == "revoked" || ["refunded","revoked"].contains(g.purchase) { return value("revoked","stale","revoked") }
        // A backend rejection/unknown result cannot be replaced with local proof.
        guard g.confirmed, g.proofValid, g.authority == "nativeStore", g.verification == "locallyVerified", g.purchase == "purchased", g.kind != "unknown", g.kind != "consumable", g.kind != "platformExtension", g.start >= 0, g.verifiedAt >= 0, (g.end ?? g.start) >= g.start else { return unknown }
        let perpetual = g.kind == "nonConsumable" && g.end == nil
        guard perpetual || g.end != nil else { return unknown }
        if g.status == "expired" { return value("expired","stale","expired") }
        if g.status == "suspended" { return value("suspended","stale","suspended") }
        guard ["active","grace"].contains(g.status) else { return unknown }
        // Never extrapolate term access on clock rollback or uncertain wall time.
        let trusted = time.trusted && time.now >= g.verifiedAt
        if trusted && time.now < g.start { return value("inactive","locallyVerified","notStarted") }
        if trusted, let end = g.end, time.now >= end { return value("expired","locallyVerified","expired") }
        if perpetual && policy.mode == .preserveVerifiedPerpetual && g.status == "active" && g.start <= g.verifiedAt {
            return value("active",trusted && time.now-g.verifiedAt < policy.maxAgeMs ? "locallyVerified" : "stale","perpetual")
        }
        guard trusted, policy.maxAgeMs > 0, time.now-g.verifiedAt < policy.maxAgeMs else { return unknown }
        // This is a freshness bound, not an invented subscription grace period.
        let bound = g.verifiedAt.addingReportingOverflow(policy.maxAgeMs)
        guard !bound.overflow else { return unknown }
        return value(g.status,"locallyVerified","validGrant",min(g.end ?? bound.partialValue,bound.partialValue))
    }
    static func aggregate(_ values: [GrantValue], complete: Bool) -> GrantValue {
        for status in ["active","grace"] {
            let matching = values.filter { $0.status == status }
            if !matching.isEmpty {
                let end = matching.contains { $0.until == nil } ? nil : matching.compactMap(\.until).max()
                return GrantValue(status:status,freshness:matching.contains { $0.freshness == "serverVerified" } ? "serverVerified" : matching.contains { $0.freshness == "locallyVerified" } ? "locallyVerified" : "stale",reason:"validGrant",until:end)
            }
        }
        if !complete || values.contains(where: { $0.status == "unknown" }) { return unknown }
        return ["suspended","expired","revoked","inactive"].compactMap { state in values.first { $0.status == state } }.first ?? GrantValue(status:"inactive",freshness:"locallyVerified",reason:"noGrant",until:nil)
    }
}

/// Trusted native verification seam. Must revalidate the protected proof, scope,
/// current authority, product type and effective dates. Never supplied over a channel.
/// No production adapter is installed by this PR.
struct GrantOrigin {
    let context: String, transaction: String, item: String, config: String, definition: String, delivery: String
    let kind: String, start: Int64, end: Int64?, sourceVersion: Int64, verifiedAt: Int64; let evidenceRef: String
}
struct GrantRead: Equatable { let key: String; let value: GrantValue; let revision: Int64 }
struct GrantCursor { let ledger: String, context: String, after: String; let revision: Int64; let time: GrantTime; let policy: GrantPolicy; let trusted: Bool }
struct GrantPage { let entries: [GrantRead]; let next: GrantCursor? }

/// Executor-only. No public mutator, no automatic delivery, no store/network I/O.
final class EntitlementEngine {
    private let db: SQLiteStorage
    private let revalidate: (GrantOrigin) throws -> Bool
    private let subscriptions: SubscriptionRepository
    init(db: SQLiteStorage, verifySubscription: @escaping (SubscriptionFact) throws -> Bool = { _ in false }, fixedTermDuration: @escaping (SubscriptionFact) throws -> Int64? = { _ in nil }, revalidate: @escaping (GrantOrigin) throws -> Bool) { self.db = db; self.revalidate = revalidate; self.subscriptions = SubscriptionRepository(db:db,verify:verifySubscription,fixedTermDuration:fixedTermDuration) }
    private func evaluate(_ g: GrantFact, origin: GrantOrigin, policy: GrantPolicy, time: GrantTime) throws -> GrantValue {
        if g.kind != "consumable", let q=try db.rows("SELECT refunded_quantity FROM adjustment_observations WHERE context_id=? AND item_id=? ORDER BY source_version DESC LIMIT 1",[origin.context,origin.item],limit:1).first?[0], q != "0" {
            return GrantValue(status:"revoked",freshness:"stale",reason:"verifiedAdjustment",until:nil)
        }
        // Sharing is revocable; never treat a family grant as durable offline lifetime ownership.
        let shared = try db.rows("SELECT ownership FROM apple_ownership WHERE context_id=? AND transaction_id=?",[origin.context,origin.transaction],limit:1).first?[0] == "familyShared"
        let policy = shared ? GrantPolicy(mode:.requireFresh,maxAgeMs:policy.maxAgeMs,namedMappings:policy.namedMappings,completeCoverage:policy.completeCoverage) : policy
        if !SubscriptionProjection.kinds.contains(g.kind) || g.revoked != nil || g.status == "revoked" || ["revoked","refunded"].contains(g.purchase) { return GrantProjection.evaluate(g,policy:policy,time:time) }
        guard g.confirmed,g.proofValid,g.authority=="nativeStore",g.verification=="locallyVerified",g.purchase=="purchased",["active","grace"].contains(g.status) else { return GrantProjection.unknown }
        return try subscriptions.project(context:origin.context,item:origin.item,policy:policy,time:time)
    }
    func recordSubscription(_ fact: SubscriptionFact, policy: GrantPolicy, time: GrantTime, persistEvidence: ((Int64) throws -> Void)? = nil) throws {
        try validate(policy,time)
        try db.transaction {
            if try subscriptions.existing(fact) { return }
            let current=try LedgerRepository(db).currentRevision(); try check(current < 9_007_199_254_740_991)
            let revision=current+1
            try db.execute("UPDATE sdk_meta SET value=? WHERE key='revision'",[String(revision)])
            try subscriptions.insert(fact,revision:revision)
            try persistEvidence?(revision)
            let safe=try clock(context:fact.context,time:time,record:true)
            if fact.status=="revoked" {
                let jobs=try db.rows("SELECT j.id,j.transaction_id,j.state,j.last_error FROM completion_jobs j JOIN transaction_items i ON i.transaction_id=j.transaction_id AND i.context_id=j.context_id WHERE i.context_id=? AND i.id=? AND j.state NOT IN ('completed','blocked','uncertain')",[fact.context,fact.item],limit:3)
                for job in jobs {
                    let state = job[2] == "inFlight" && job[3] == "dispatchReserved" ? "uncertain" : "blocked"
                    try db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,lease_epoch=lease_epoch+1,last_error='subscriptionRevoked' WHERE context_id=? AND id=?",[state,fact.context,job[0]])
                    try db.execute("UPDATE transactions SET completion_state=CASE WHEN completion_state='uncertain' OR EXISTS(SELECT 1 FROM completion_jobs j WHERE j.context_id=transactions.context_id AND j.transaction_id=transactions.id AND j.state='uncertain') THEN 'uncertain' ELSE 'blocked' END WHERE context_id=? AND id=? AND completion_state<>'completed'",[fact.context,job[1]])
                    try db.execute("INSERT INTO event_outbox VALUES(?,?,?,'completionChanged',?,?,?)",[String(revision),UUID().uuidString.lowercased(),fact.context,job[0],"{\"state\":\"\(state)\"}",String(fact.verifiedAt)])
                }
            }
            do {
                let keys=try db.rows("SELECT DISTINCT e.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions e ON e.context_id=g.context_id AND e.id=g.definition_id WHERE g.context_id=? AND (g.item_id=? OR g.item_id=?)",[fact.context,fact.item,fact.predecessor],limit:1024)
                try check(policy.namedMappings || keys.isEmpty)
                for key in keys { _=try persistProjection(context:fact.context,key:key[0]!,policy:policy,time:safe,revision:revision) }
            }
        }
    }
    // Called by PurchaseAdjustments inside the same ledger transaction.
    func reprojectAdjustedItem(storage:SQLiteStorage,context:String,item:String,policy:GrantPolicy,time:GrantTime,revision:Int64) throws {
        try check(storage === db)
        try validate(policy,time)
        let safe=try clock(context:context,time:time,record:true)
        let keys=try db.rows("SELECT DISTINCT e.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions e ON e.context_id=g.context_id AND e.id=g.definition_id WHERE g.context_id=? AND g.item_id=?",[context,item],limit:1024)
        try check(policy.namedMappings || keys.isEmpty)
        for key in keys { _=try persistProjection(context:context,key:key[0]!,policy:policy,time:safe,revision:revision) }
    }
    private func check(_ condition: @autoclosure () throws -> Bool) throws { guard try condition() else { throw StorageFault.constraint } }
    private func integer(_ s: String?) throws -> Int64 { guard let v = s.flatMap(Int64.init), v >= 0 else { throw StorageFault.corrupt }; return v }
    private func optionalInt(_ s: String?) throws -> Int64? { if s == nil { return nil }; return try integer(s) }
    private func validate(_ policy: GrantPolicy, _ time: GrantTime) throws { try check(time.now >= 0 && policy.maxAgeMs > 0 && policy.maxAgeMs <= 9_007_199_254_740_991 && time.now <= 9_007_199_254_740_991) }
    // Exact config revision and mapping rule are pinned by item and delivery. No current-config remapping.
    private let origins = """
    SELECT i.id,t.id,s.config_id,e.id,d.id,i.verified_kind,i.effective_from,i.effective_until,t.source_revision,t.observed_at,t.purchase_state,t.verification_state,t.evidence_ref,d.state,p.kind,p.delivery_policy,m.rule_json,d.confirmed_at
    FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id AND i.context_id=d.context_id
    JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
    JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id
    JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id
    JOIN product_entitlements m ON m.product_definition_id=p.id AND m.context_id=p.context_id AND m.config_id=p.config_id AND m.rule_version=d.mapping_version
    JOIN entitlement_definitions e ON e.id=m.entitlement_definition_id AND e.context_id=m.context_id AND e.config_id=m.config_id AND e.entitlement_key=d.benefit_key
    WHERE d.context_id=? AND d.id=? AND e.aggregation_policy='any' AND d.quantity=i.quantity
    """
    private func origin(context: String, delivery: String) throws -> (GrantOrigin, [String?]) {
        guard let r = try db.rows(origins,[context,delivery],limit:1).first, let start = r[6], let kind = r[5], kind == r[14], !["unknown","consumable","platformExtension"].contains(kind), r[16] == "{}", r[13] == "confirmed", r[17] != nil, r[12] != nil, ["applicationConfirmed","sdkManaged"].contains(r[15] ?? "") else { throw StorageFault.constraint }
        let o = GrantOrigin(context:context,transaction:r[1]!,item:r[0]!,config:r[2]!,definition:r[3]!,delivery:delivery,kind:kind,start:try integer(start),end:try optionalInt(r[7]),sourceVersion:try integer(r[8]),verifiedAt:try integer(r[9]),evidenceRef:r[12]!)
        try check(o.end.map { $0 >= o.start } ?? (kind == "nonConsumable"))
        return (o,r)
    }
    /// Rebuild one grant from a previously confirmed delivery, never confirm delivery here.
    /// Explicit policy is required; unknown kinds or unsigned/unvalidated origins fail closed.
    func rebuildGrant(context: String, delivery: String, policy: GrantPolicy, time: GrantTime) throws {
        try LedgerRepository(db).write { revision in
            try projectInWrite(context:context, delivery:delivery, policy:policy, time:time, revision:revision)
        }
    }
    // Caller owns the ledger write and its outbox revision.
    func projectInWrite(context: String, delivery: String, policy: GrantPolicy, time: GrantTime, revision: Int64) throws {
        try validate(policy,time); try check(policy.namedMappings)
        let (o,r) = try origin(context:context,delivery:delivery)
        try check(r[10] == "purchased" && r[11] == "locallyVerified")
        try check(try revalidate(o))
        let existing = try db.rows("SELECT id,config_id,effective_from,expires_at,status FROM entitlement_grants WHERE context_id=? AND definition_id=? AND item_id=? AND delivery_id=?",[context,o.definition,o.item,delivery],limit:1).first
        if let e = existing { try check(e[1] == o.config && e[2] == String(o.start) && e[3] == o.end.map(String.init)) } else {
        try db.execute("INSERT INTO entitlement_grants(id,context_id,definition_id,item_id,delivery_id,status,effective_from,expires_at,authority,last_verified_at,source_version,config_id) VALUES(?,?,?,?,?,'active',?,?,'nativeStore',?,?,?)",[UUID().uuidString.lowercased(),context,o.definition,o.item,delivery,String(o.start),o.end.map(String.init),String(o.verifiedAt),String(o.sourceVersion),o.config])
        }
        guard let key = try db.rows("SELECT entitlement_key FROM entitlement_definitions WHERE context_id=? AND id=?",[context,o.definition],limit:1).first?[0] else { throw StorageFault.corrupt }
        _ = try persistProjection(context:context,key:key,policy:policy,time:time,revision:revision)
    }
    private func clock(context: String, time: GrantTime, record: Bool) throws -> GrantTime {
        let prior = try db.rows("SELECT trusted_at FROM entitlement_clock WHERE context_id=?",[context],limit:1).first
        let high = try prior.map { try integer($0[0]) } ?? 0
        let trusted = time.trusted && time.now >= high
        if record && trusted && (prior == nil || time.now > high) {
            try db.execute("INSERT OR IGNORE INTO entitlement_clock(context_id,trusted_at) VALUES(?,?)",[context,String(time.now)])
            try db.execute("UPDATE entitlement_clock SET trusted_at=? WHERE context_id=?",[String(time.now),context])
        }
        return GrantTime(now:time.now,trusted:trusted)
    }
    private func project(context: String, key: String, policy: GrantPolicy, time: GrantTime) throws -> GrantValue {
        if !policy.namedMappings { return GrantProjection.unknown }
        let rows = try db.rows("SELECT g.delivery_id,g.status,g.authority,g.effective_from,g.expires_at,g.revoked_at,g.last_verified_at,g.source_version,g.config_id,g.definition_id,g.item_id FROM entitlement_grants g JOIN entitlement_definitions e ON e.id=g.definition_id AND e.context_id=g.context_id WHERE g.context_id=? AND e.entitlement_key=?",[context,key],limit:1024)
        var values = [GrantValue]()
        for g in rows {
            if g[1] == "revoked" || g[5] != nil { values.append(GrantValue(status:"revoked",freshness:"stale",reason:"revoked",until:nil)); continue }
            do {
                let (o,r) = try origin(context:context,delivery:g[0]!)
                let matches = g[8] == o.config && g[9] == o.definition && g[10] == o.item && g[3] == String(o.start) && g[4] == o.end.map(String.init) && g[7] == String(o.sourceVersion) && g[6] == String(o.verifiedAt)
                let valid = matches ? try revalidate(o) : false
                values.append(try evaluate(GrantFact(status:g[1]!,authority:g[2]!,kind:o.kind,purchase:r[10]!,verification:r[11]!,start:o.start,end:o.end,revoked:nil,verifiedAt:o.verifiedAt,confirmed:true,proofValid:valid),origin:o,policy:policy,time:time))
            } catch let fault as StorageFault { if fault != .constraint { throw fault }; values.append(GrantProjection.unknown) }
              catch is EvidenceFault { values.append(GrantProjection.unknown) }
        }
        return GrantProjection.aggregate(values,complete:policy.completeCoverage)
    }
    /// Product-only mode: observed verified ownership is not a named entitlement.
    func productOwnership(context: String, storeProduct: String, policy: GrantPolicy, time: GrantTime) throws -> GrantValue {
        try validate(policy,time)
        var value = GrantProjection.unknown
        try db.transaction {
            try check(try db.rows("SELECT id FROM store_products WHERE context_id=? AND id=?",[context,storeProduct],limit:1).count == 1)
            let safe = try clock(context:context,time:time,record:true)
            let rows = try db.rows("SELECT i.id,t.id,s.config_id,i.verified_kind,i.effective_from,i.effective_until,t.source_revision,t.observed_at,t.purchase_state,t.verification_state,t.evidence_ref,p.kind FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id WHERE i.context_id=? AND s.id=?",[context,storeProduct],limit:1024)
            var values = [GrantValue]()
            for r in rows {
                guard let start=r[4], let ref=r[10], let kind=r[3], kind == r[11] else { values.append(GrantProjection.unknown); continue }
                let o = GrantOrigin(context:context,transaction:r[1]!,item:r[0]!,config:r[2]!,definition:"",delivery:"",kind:kind,start:try integer(start),end:try optionalInt(r[5]),sourceVersion:try integer(r[6]),verifiedAt:try integer(r[7]),evidenceRef:ref)
                let valid: Bool
                do { valid = try revalidate(o) } catch is EvidenceFault { values.append(GrantProjection.unknown); continue }
                values.append(try evaluate(GrantFact(status:"active",authority:"nativeStore",kind:kind,purchase:r[8]!,verification:r[9]!,start:o.start,end:o.end,revoked:nil,verifiedAt:o.verifiedAt,confirmed:true,proofValid:valid),origin:o,policy:policy,time:safe))
            }
            value = GrantProjection.aggregate(values,complete:policy.completeCoverage)
        }
        return value
    }
    func refresh(context: String, key: String, policy: GrantPolicy, time: GrantTime) throws -> GrantRead {
        try validate(policy,time); try check(policy.namedMappings)
        var output: GrantRead?
        try LedgerRepository(db).write { revision in
            try check(try db.rows("SELECT id FROM entitlement_definitions WHERE context_id=? AND entitlement_key=? LIMIT 1",[context,key],limit:1).count == 1)
            output = try persistProjection(context:context,key:key,policy:policy,time:time,revision:revision)
        }
        guard let output = output else { throw StorageFault.corrupt }; return output
    }
    private func persistProjection(context: String, key: String, policy: GrantPolicy, time: GrantTime, revision: Int64) throws -> GrantRead {
        let safeTime = try clock(context:context,time:time,record:true)
        let v = try project(context:context,key:key,policy:policy,time:safeTime)
        let old = try db.rows("SELECT status,freshness,reason_code,valid_until FROM entitlements WHERE context_id=? AND entitlement_key=?",[context,key],limit:1).first
        let fields: [String?] = [v.status,v.freshness,v.reason,v.until.map(String.init)]
        try db.execute("INSERT OR IGNORE INTO entitlements(context_id,entitlement_key,status,computed_revision,freshness,reason_code) VALUES(?,?,'unknown',?,'unknown','initial')",[context,key,String(revision)])
        try db.execute("UPDATE entitlements SET status=?,freshness=?,reason_code=?,valid_until=?,computed_revision=? WHERE context_id=? AND entitlement_key=?",fields + [String(revision),context,key])
        if old != fields {
            try db.execute("INSERT INTO entitlement_history(id,context_id,entitlement_key,from_state,to_state,reason,revision,occurred_at) VALUES(?,?,?,?,?,?,?,?)",[UUID().uuidString.lowercased(),context,key,old?[0] ?? "unknown",v.status,v.reason,String(revision),String(time.now)])
            try db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'entitlementChanged',?,?,?)",[String(revision),UUID().uuidString.lowercased(),context,key,"{\"status\":\"\(v.status)\"}",String(time.now)])
        }
        return GrantRead(key:key,value:v,revision:revision)
    }
    /// Live as-of reads use a fenced snapshot; cursor invalidates on revision/time change.
    func page(context: String, policy: GrantPolicy, time: GrantTime, limit: Int, cursor: GrantCursor? = nil) throws -> GrantPage {
        try validate(policy,time); try check((1...100).contains(limit)); var output: GrantPage?
        try db.transaction {
            try check(try db.rows("SELECT id FROM contexts WHERE id=?",[context],limit:1).count == 1)
            let ledger = try db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'"), revision = try LedgerRepository(db).currentRevision()
            if let c = cursor { try check(c.ledger == ledger && c.context == context && c.revision == revision && c.time == time && c.policy == policy && !c.after.isEmpty) }
            let safeTime = try clock(context:context,time:time,record:true)
            if let c = cursor { try check(c.trusted == safeTime.trusted) }
            let keys = policy.namedMappings ? try db.rows("SELECT DISTINCT entitlement_key FROM entitlement_definitions WHERE context_id=? AND entitlement_key>? ORDER BY entitlement_key LIMIT ?",[context,cursor?.after ?? "",String(limit+1)],limit:limit+1) : []
            let entries = try keys.prefix(limit).map { row in GrantRead(key:row[0]!,value:try project(context:context,key:row[0]!,policy:policy,time:safeTime),revision:revision) }
            output = GrantPage(entries:entries,next:keys.count > limit ? entries.last.map { GrantCursor(ledger:ledger,context:context,after:$0.key,revision:revision,time:time,policy:policy,trusted:safeTime.trusted) } : nil)
        }
        guard let output = output else { throw StorageFault.corrupt }; return output
    }
}

// PSDK-24: normalized, native-only subscription observations. Source versions are
// adapter-specific monotonic versions per item, never invented universal renewal IDs.
struct SubscriptionFact: Equatable {
    let context: String, item: String, chain: String, authority: String, status: String
    let version: Int64, start: Int64, paidUntil: Int64?, graceUntil: Int64?, effectiveAt: Int64, verifiedAt: Int64
    let autoRenew: Bool?, predecessor: String?, replacementAt: Int64?, offerKind: String, offerDigest: String?, proofDigest: String
    var fields: [String?] { [context,item,String(version),chain,authority,status,autoRenew.map { $0 ? "1":"0" },String(start),paidUntil.map(String.init),graceUntil.map(String.init),String(effectiveAt),String(verifiedAt),predecessor,replacementAt.map(String.init),offerKind,offerDigest,proofDigest] }
    init(context: String,item: String,chain: String,authority: String,status: String,version: Int64,start: Int64,paidUntil: Int64?,graceUntil: Int64? = nil,effectiveAt: Int64,verifiedAt: Int64,autoRenew: Bool? = nil,predecessor: String? = nil,replacementAt: Int64? = nil,offerKind: String = "unknown",offerDigest: String? = nil,proofDigest: String) {
        self.context=context; self.item=item; self.chain=chain; self.authority=authority; self.status=status; self.version=version; self.start=start; self.paidUntil=paidUntil; self.graceUntil=graceUntil; self.effectiveAt=effectiveAt; self.verifiedAt=verifiedAt; self.autoRenew=autoRenew; self.predecessor=predecessor; self.replacementAt=replacementAt; self.offerKind=offerKind; self.offerDigest=offerDigest; self.proofDigest=proofDigest
    }
    init(row r: [String?]) throws {
        func number(_ i: Int) throws -> Int64? { guard let raw=r[i] else { return nil }; guard let n=Int64(raw),n>=0 else { throw StorageFault.corrupt }; return n }
        guard let v=try number(2),let s=try number(7),let e=try number(10),let t=try number(11) else { throw StorageFault.corrupt }
        self.init(context:r[0]!,item:r[1]!,chain:r[3]!,authority:r[4]!,status:r[5]!,version:v,start:s,paidUntil:try number(8),graceUntil:try number(9),effectiveAt:e,verifiedAt:t,autoRenew:r[6].map{$0=="1"},predecessor:r[12],replacementAt:try number(13),offerKind:r[14]!,offerDigest:r[15],proofDigest:r[16]!)
    }
}
enum SubscriptionProjection {
    static let kinds: Set<String> = ["autoRenewing","nonRenewing","prepaid","installment"]
    static let states: Set<String> = ["unknown","active","grace","billingRetry","accountHold","paused","cancelled","expired","revoked","pending"]
    static func fixedTermEnd(start: Int64, durationMs: Int64) -> Int64? {
        guard start >= 0,durationMs > 0 else { return nil }; let result=start.addingReportingOverflow(durationMs); return result.overflow ? nil : result.partialValue
    }
    // Wall clock is never a source of authority. Compare it with an independently trusted reference.
    static func checkSkew(reference: Int64, wall: Int64, maxSkew: Int64) -> GrantTime {
        guard reference >= 0, wall >= 0, maxSkew >= 0 else { return GrantTime(now:max(0,reference),trusted:false) }
        return GrantTime(now:reference,trusted:max(reference,wall)-min(reference,wall)<=maxSkew)
    }
    static func evaluate(_ f: SubscriptionFact, policy: GrantPolicy, time: GrantTime) -> GrantValue {
        let unknown=GrantProjection.unknown
        guard time.trusted,time.now>=f.verifiedAt,time.now>=f.effectiveAt else { return unknown }
        let freshness=f.authority == "serverVerified" ? "serverVerified" : "locallyVerified"
        if f.status == "revoked" { return GrantValue(status:"revoked",freshness:freshness,reason:"revoked",until:nil) }
        if f.status == "expired" { return GrantValue(status:"expired",freshness:freshness,reason:"expired",until:nil) }
        guard !["unknown","pending"].contains(f.status) else { return unknown }
        guard let paid=f.paidUntil,paid>f.start else { return unknown }
        if time.now<f.start { return GrantValue(status:"inactive",freshness:freshness,reason:"notStarted",until:nil) }
        if ["billingRetry","accountHold","paused"].contains(f.status) { return GrantValue(status:"suspended",freshness:freshness,reason:f.status,until:nil) }
        let end: Int64
        if f.status == "grace" { guard let grace=f.graceUntil,grace>paid else { return unknown }; end=grace }
        else { guard ["active","cancelled"].contains(f.status) else { return unknown }; end=paid }
        if time.now>=end { return GrantValue(status:"expired",freshness:freshness,reason:"expired",until:nil) }
        guard let bound=fixedTermEnd(start:f.verifiedAt,durationMs:policy.maxAgeMs),time.now<bound else { return unknown }
        return GrantValue(status:f.status=="grace" ? "grace":"active",freshness:freshness,reason:f.status,until:min(end,bound))
    }
}

/// All methods execute on the existing SQLite owner. `verify` must validate the
/// normalized status, dates, scope, source version and replacement relation against protected proof.
/// It is not a Dart callback; no production verifier is installed in this PR.
final class SubscriptionRepository {
    let db: SQLiteStorage; let verify: (SubscriptionFact) throws -> Bool
    private let fixedTermDuration: (SubscriptionFact) throws -> Int64?
    init(db: SQLiteStorage,verify: @escaping (SubscriptionFact) throws -> Bool,fixedTermDuration: @escaping (SubscriptionFact) throws -> Int64? = { _ in nil }) { self.db=db; self.verify=verify; self.fixedTermDuration=fixedTermDuration }
    private func proofValid(_ f: SubscriptionFact) throws -> Bool {
        guard try verify(f), let kind=try db.rows("SELECT verified_kind FROM transaction_items WHERE context_id=? AND id=?",[f.context,f.item],limit:1).first?[0] else { return false }
        if kind != "nonRenewing" { return true }
        guard f.autoRenew != true, f.graceUntil == nil, f.predecessor == nil, ["active","expired","revoked","unknown","pending"].contains(f.status) else { return false }
        if f.status != "active" { return true }
        // The host verifier must return the pinned developer-configured duration,
        // not derive it from the claimed expiry or a current mutable configuration.
        guard let duration=try fixedTermDuration(f),let end=SubscriptionProjection.fixedTermEnd(start:f.start,durationMs:duration) else { return false }
        return f.paidUntil==end
    }
    private static let columns="context_id,item_id,source_version,chain_digest,authority,status,auto_renew,period_start,paid_until,grace_until,effective_at,verified_at,predecessor_item,replacement_at,offer_kind,offer_digest,proof_digest"
    private func require(_ ok: @autoclosure () throws -> Bool) throws { guard try ok() else { throw StorageFault.constraint } }
    func latest(_ context: String,_ item: String,asOf: Int64? = nil) throws -> SubscriptionFact? {
        let filter=asOf == nil ? "" : " AND effective_at<=?"
        return try db.rows("SELECT \(Self.columns) FROM subscription_observations WHERE context_id=? AND item_id=?\(filter) ORDER BY source_version DESC LIMIT 1",[context,item]+(asOf.map{[String($0)]} ?? []),limit:1).first.map(SubscriptionFact.init(row:))
    }
    // Called inside the owning writer transaction. Duplicate/stale handling precedes mutations.
    func insert(_ f: SubscriptionFact,revision: Int64) throws {
        let max: Int64=9_007_199_254_740_991
        try require(([f.version,f.start,f.effectiveAt,f.verifiedAt]+[f.paidUntil,f.graceUntil,f.replacementAt].compactMap{$0}).allSatisfy{(0...max).contains($0)})
        func digest(_ s: String) -> Bool { s.utf8.count==64 && s.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)} }
        try require(digest(f.chain)&&digest(f.proofDigest)&&(f.offerDigest.map(digest) ?? true)&&SubscriptionProjection.states.contains(f.status))
        try require(f.status != "revoked" || f.effectiveAt<=f.verifiedAt)
        try require(f.paidUntil.map{$0>f.start} ?? true); try require(f.graceUntil.map{f.paidUntil != nil && $0>f.paidUntil!} ?? true)
        try require((f.predecessor == nil)==(f.replacementAt == nil))
        guard let item=try db.rows("SELECT i.verified_kind,t.provider,t.purchase_state,t.verification_state FROM transaction_items i JOIN transactions t ON t.context_id=i.context_id AND t.id=i.transaction_id WHERE i.context_id=? AND i.id=?",[f.context,f.item],limit:1).first else { throw StorageFault.constraint }
        try require(SubscriptionProjection.kinds.contains(item[0] ?? "") && (item[2]=="purchased" || (f.status=="revoked" && ["revoked","refunded"].contains(item[2] ?? ""))) && ["locallyVerified","serverVerified"].contains(item[3] ?? ""))
        try require(f.authority=="serverVerified" || (f.authority=="nativeStore" && item[1]=="apple"))
        try require(try proofValid(f))
        if let prior=try latest(f.context,f.item) {
            try require(f.version>prior.version && f.verifiedAt>=prior.verifiedAt && f.effectiveAt>=prior.effectiveAt && f.start>=prior.start && f.chain==prior.chain && f.authority==prior.authority && f.predecessor==prior.predecessor && f.replacementAt==prior.replacementAt && (prior.status != "revoked" || f.status=="revoked"))
        }
        if let predecessor=f.predecessor,try latest(f.context,f.item)==nil {
            try require(f.replacementAt.map{$0>=f.start} ?? false)
            guard let prior=try latest(f.context,predecessor),prior.chain==f.chain,prior.authority==f.authority,prior.start<f.start, predecessor != f.item else { throw StorageFault.constraint }
            try require(try db.rows("SELECT item_id FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND item_id<>? LIMIT 1",[f.context,predecessor,f.item],limit:1).isEmpty)
        }
        try db.execute("INSERT INTO subscription_observations(\(Self.columns),revision) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",f.fields+[String(revision)])
        try db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'subscriptionChanged',?,?,?)",[String(revision),UUID().uuidString.lowercased(),f.context,f.item,"{\"status\":\"\(f.status)\"}",String(f.verifiedAt)])
    }
    func existing(_ f: SubscriptionFact) throws -> Bool {
        guard let r=try db.rows("SELECT \(Self.columns) FROM subscription_observations WHERE context_id=? AND item_id=? AND source_version=?",[f.context,f.item,String(f.version)],limit:1).first else { return false }
        try require(try SubscriptionFact(row:r)==f); try require(try proofValid(f)); return true
    }
    func project(context: String,item: String,policy: GrantPolicy,time: GrantTime) throws -> GrantValue {
        guard let f=try latest(context,item,asOf:time.now),try proofValid(f) else { return GrantProjection.unknown }
        // Only explicitly linked, effective and verified replacements suppress a predecessor.
        let successors=try db.rows("SELECT DISTINCT item_id FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND replacement_at<=?",[context,item,String(time.now)],limit:2)
        for row in successors {
            guard let next=try latest(context,row[0]!,asOf:time.now) else { continue }
            if next.predecessor==item,next.chain==f.chain,next.authority==f.authority, time.trusted,time.now>=next.verifiedAt,try proofValid(next),["active","cancelled","grace","expired","revoked","billingRetry","accountHold","paused"].contains(next.status),next.paidUntil != nil {
                return GrantValue(status:"expired",freshness:next.authority=="serverVerified" ? "serverVerified":"locallyVerified",reason:"replaced",until:nil)
            }
            return GrantProjection.unknown
        }
        if let replacement=f.replacementAt,time.now<replacement { return time.trusted && time.now>=f.verifiedAt ? GrantValue(status:"inactive",freshness:"stale",reason:"replacementScheduled",until:nil) : GrantProjection.unknown }
        let value=SubscriptionProjection.evaluate(f,policy:policy,time:time)
        guard let until=value.until, ["active","grace"].contains(value.status) else { return value }
        // Never cache access beyond a recorded future status or replacement boundary.
        let next=try db.rows("SELECT MIN(boundary) FROM (SELECT effective_at AS boundary FROM subscription_observations WHERE context_id=? AND item_id=? AND effective_at>? UNION ALL SELECT replacement_at AS boundary FROM subscription_observations WHERE context_id=? AND predecessor_item=? AND replacement_at>?)",[context,item,String(time.now),context,item,String(time.now)],limit:1).first?[0].flatMap(Int64.init)
        return GrantValue(status:value.status,freshness:value.freshness,reason:value.reason,until:min(until,next ?? until))
    }
}
