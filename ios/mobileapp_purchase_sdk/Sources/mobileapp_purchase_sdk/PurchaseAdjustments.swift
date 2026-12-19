import Foundation

// Internal trusted seam: the verifier must authenticate the complete cumulative item fact,
// provider event identity, pinned account, proof, ordering and settlement directive.
// A notification hint or missing ownership is never a verified fact.
struct AdjustmentFact {
    let item: String, event: String, proof: String, reason: String
    let version: Int64, refunded: Int64?, verifiedAt: Int64, effectiveAt: Int64
    let stopSettlement: Bool
}
struct AdjustmentIntent: Equatable {
    let id: String, item: String, key: String, reason: String, state: String
    let delta: Int64, refunded: Int64, version: Int64
}
enum AdjustmentResult: Equatable { case recorded(AdjustmentIntent), unchanged, requery }
final class PurchaseAdjustments {
    let db: SQLiteStorage, context: String, subject: String
    private let verify: (AdjustmentFact,String,String,String) throws -> Bool
    init(_ db: SQLiteStorage,context: String,subject: String,verify: @escaping (AdjustmentFact,String,String,String) throws -> Bool) { self.db=db; self.context=context; self.subject=subject; self.verify=verify }
    private func check(_ condition: @autoclosure () throws -> Bool) throws { guard try condition() else { throw StorageFault.constraint } }
    private struct NoChange: Error { let result: AdjustmentResult }
    private let select = "SELECT a.id,a.item_id,a.idempotency_key,a.reason,CASE WHEN c.adjustment_id IS NOT NULL THEN 'confirmed' ELSE a.state END,a.quantity_delta,o.refunded_quantity,o.source_version,a.source_event_key,o.proof_digest,o.verified_at,a.effective_at,o.stop_settlement,c.confirmation_digest FROM adjustment_records a JOIN adjustment_observations o ON o.context_id=a.context_id AND o.adjustment_id=a.id JOIN contexts x ON x.id=a.context_id LEFT JOIN adjustment_confirmations c ON c.context_id=a.context_id AND c.adjustment_id=a.id WHERE a.context_id=? AND x.subject_ref=?"
    private func intent(_ r:[String?]) throws -> AdjustmentIntent {
        guard let d=r[5].flatMap(Int64.init),let q=r[6].flatMap(Int64.init),let v=r[7].flatMap(Int64.init) else { throw StorageFault.corrupt }
        return AdjustmentIntent(id:r[0]!,item:r[1]!,key:r[2]!,reason:r[3]!,state:r[4]!,delta:d,refunded:q,version:v)
    }
    func history(after:String="",limit:Int=32) throws -> [AdjustmentIntent] {
        try check((1...100).contains(limit)); return try db.rows(select+" AND a.id>? ORDER BY a.id LIMIT ?",[context,subject,after,String(limit)],limit:limit).map(intent)
    }
    func pending(limit:Int=32) throws -> [AdjustmentIntent] {
        try check((1...100).contains(limit)); return try db.rows(select+" AND o.host_required=1 AND c.adjustment_id IS NULL AND NOT EXISTS(SELECT 1 FROM adjustment_observations p WHERE p.context_id=o.context_id AND p.item_id=o.item_id AND p.source_version<o.source_version AND p.host_required=1 AND NOT EXISTS(SELECT 1 FROM adjustment_confirmations c2 WHERE c2.context_id=p.context_id AND c2.adjustment_id=p.adjustment_id)) ORDER BY o.revision,a.id LIMIT ?",[context,subject,String(limit)],limit:limit).map(intent)
    }
    func record(_ f:AdjustmentFact,now:Int64,reproject:(String,Int64)throws->Void) throws -> AdjustmentResult {
        try check(EvidenceReference.isDigest(f.event) && EvidenceReference.isDigest(f.proof) && f.version>=0 && f.effectiveAt>=0 && f.effectiveAt<=f.verifiedAt && f.verifiedAt<=now && now<=9_007_199_254_740_991 && ["refund","revocation","reversal"].contains(f.reason))
        var result:AdjustmentResult = .unchanged
        do { try LedgerRepository(db).write { rev in
            guard let r=try db.rows("SELECT i.quantity,i.verified_kind,t.id,t.provider,t.store_identity_digest,t.verification_state,t.purchase_state FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN contexts c ON c.id=i.context_id WHERE i.context_id=? AND c.subject_ref=? AND i.id=?",[context,subject,f.item],limit:1).first,let qty=r[0].flatMap(Int64.init), (1...2147483647).contains(qty),let kind=r[1],let tx=r[2],let provider=r[3],let identity=r[4], ["locallyVerified","serverVerified"].contains(r[5] ?? ""),["purchased","refunded","revoked","expired"].contains(r[6] ?? "") else { throw StorageFault.constraint }
            try check(try verify(f,context,provider,identity))
            guard let q=f.refunded else { throw NoChange(result:.requery) }
            try check(q>=0 && q<=qty && (q<qty || f.stopSettlement) && (kind=="consumable" || qty==1) && !["unknown","platformExtension"].contains(kind))
            if let old=try db.rows(select+" AND a.item_id=? AND a.source_event_key=?",[context,subject,f.item,f.event],limit:1).first {
                try check(old[3]==f.reason && old[6]==String(q) && old[7]==String(f.version) && old[9]==f.proof && old[10]==String(f.verifiedAt) && old[11]==String(f.effectiveAt) && old[12]==(f.stopSettlement ? "1":"0")); throw NoChange(result:.recorded(try intent(old)))
            }
            let prior=try db.rows(select+" AND a.item_id=? ORDER BY o.source_version DESC LIMIT 1",[context,subject,f.item],limit:1).first
            let before=prior?[6].flatMap(Int64.init) ?? 0
            let fields=[String(f.version),f.event,f.proof,String(f.verifiedAt),String(f.effectiveAt),f.reason,String(q),f.stopSettlement ? "1":"0"]
            let watermark=try db.rows("SELECT source_version,event_digest,proof_digest,verified_at,effective_at,reason,refunded_quantity,stop_settlement FROM adjustment_watermarks WHERE context_id=? AND item_id=?",[context,f.item],limit:1).first
            if let w=watermark {
                if w[0]==fields[0] { try check(w==fields.map(Optional.some)); throw NoChange(result:.unchanged) }
                try check(f.version>Int64(w[0]!)! && f.verifiedAt>=Int64(w[3]!)! && f.effectiveAt>=Int64(w[4]!)!)
                try check(w[1] != f.event)
            }
            try db.execute("INSERT INTO adjustment_watermarks VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(context_id,item_id) DO UPDATE SET source_version=excluded.source_version,event_digest=excluded.event_digest,proof_digest=excluded.proof_digest,verified_at=excluded.verified_at,effective_at=excluded.effective_at,reason=excluded.reason,refunded_quantity=excluded.refunded_quantity,stop_settlement=excluded.stop_settlement",[context,f.item]+fields.map(Optional.some))
            if q==before { try check((prior?[12] ?? "0")==fields[7]); return }
            try check(q<before ? f.reason=="reversal" : f.reason != "reversal")
            // Only fully confirmed unit delivery can create a host debit/credit. Ambiguous
            // delivery must be reconciled by the host; never invent an adjustment amount.
            let delivered=try db.rows("SELECT state,quantity,confirmation_ref FROM delivery_records WHERE context_id=? AND item_id=? AND benefit_key='consumableUnits'",[context,f.item],limit:1).first
            let host = kind=="consumable" && delivered?[0]=="confirmed" && delivered?[1]==String(qty) && delivered?[2] != nil
            let id=UUID().uuidString.lowercased(), key=(UUID().uuidString+UUID().uuidString).replacingOccurrences(of:"-",with:"").lowercased()
            try db.execute("INSERT INTO adjustment_records VALUES(?,?,?,?,?,?,?,?,?)",[id,context,f.item,f.event,String(before-q),f.reason,host ? "awaiting":"unknown",key,String(f.effectiveAt)])
            try db.execute("INSERT INTO adjustment_observations VALUES(?,?,?,?,?,?,?,?,?,?)",[context,id,f.item,String(f.version),String(q),f.proof,String(f.verifiedAt),f.stopSettlement ? "1":"0",host ? "1":"0",String(rev)])
            if f.stopSettlement {
                let jobs=try db.rows("SELECT id,state,last_error FROM completion_jobs WHERE context_id=? AND transaction_id=? AND state NOT IN ('completed','blocked','uncertain')",[context,tx],limit:2)
                for j in jobs {
                    let state=j[1]=="inFlight" && j[2]=="dispatchReserved" ? "uncertain":"blocked"
                    try db.execute("UPDATE completion_jobs SET state=?,owner=NULL,lease_until=NULL,last_error='verifiedAdjustment' WHERE context_id=? AND id=?",[state,context,j[0]])
                    try db.execute("UPDATE transactions SET completion_state=? WHERE context_id=? AND id=?",[state,context,tx])
                    try emit("completionChanged",j[0]!,state,now,rev)
                }
            }
            try emit(host ? "adjustmentRequested":"adjustmentChanged",id,host ? "awaiting":"unknown",now,rev)
            try reproject(f.item,rev)
            result = .recorded(try intent(db.rows(select+" AND a.id=?",[context,subject,id],limit:1)[0]))
        } } catch let e as NoChange { return e.result }; return result
    }
    private func emit(_ type:String,_ id:String,_ state:String,_ now:Int64,_ rev:Int64)throws { try db.execute("INSERT INTO event_outbox VALUES(?,?,?,?,?,?,?)",[String(rev),UUID().uuidString.lowercased(),context,type,id,"{\"state\":\"\(state)\"}",String(now)]) }
    func confirm(id:String,key:String,delta:Int64,digest:String,now:Int64)throws -> AdjustmentIntent {
        try check(EvidenceReference.isDigest(digest) && now>=0 && now<=9_007_199_254_740_991); var result:AdjustmentIntent?
        do { try LedgerRepository(db).write { rev in
            guard let r=try db.rows(select+" AND a.id=?",[context,subject,id],limit:1).first else { throw StorageFault.constraint }
            let i=try intent(r); try check(i.key==key && i.delta==delta)
            if i.state=="confirmed" { try check(r[13]==digest); throw NoChange(result:.recorded(i)) }
            try check(i.state=="awaiting")
            try db.execute("INSERT INTO adjustment_confirmations VALUES(?,?,?,?,?)",[context,id,digest,String(now),String(rev)])
            try emit("adjustmentChanged",id,"confirmed",now,rev); result=try intent(db.rows(select+" AND a.id=?",[context,subject,id],limit:1)[0])
        } } catch let e as NoChange { if case let .recorded(i)=e.result { return i }; throw StorageFault.corrupt }
        guard let result=result else { throw StorageFault.corrupt }; return result
    }
}

extension EntitlementEngine {
    func recordAdjustment(_ repository:PurchaseAdjustments,fact:AdjustmentFact,policy:GrantPolicy,time:GrantTime) throws -> AdjustmentResult {
        guard time.trusted else { throw StorageFault.constraint }
        return try repository.record(fact,now:time.now) { item,rev in
            try self.reprojectAdjustedItem(storage:repository.db,context:repository.context,item:item,policy:policy,time:time,revision:rev)
        }
    }
}
