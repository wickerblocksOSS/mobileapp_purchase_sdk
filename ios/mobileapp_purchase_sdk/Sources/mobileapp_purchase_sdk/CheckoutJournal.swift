import Foundation

struct CheckoutTicket: Equatable {
    let id: String, context: String, operation: String, product: String, config: String, offer: String
    let generation: Int64, deadline: Int64, state: String
}
enum CheckoutOutcome { case localAbandon, storeCancelled, pending, uncertain, verifiedResolved }

/// Native-only executor seam. A ticket is not authority to call the store by itself.
/// Adapter must recheck live Activity/scene and offer immediately before dispatch.
final class CheckoutJournal {
    private let db: SQLiteStorage
    init(_ db: SQLiteStorage) { self.db = db }
    private func valid(_ v: String) -> Bool { !v.isEmpty && v.utf8.count <= 512 && !v.contains("\0") }
    private func number(_ v: String?) throws -> Int64 { guard let v=v, let n=Int64(v), n>=0, n<=9_007_199_254_740_991 else { throw StorageFault.corrupt }; return n }
    private func read(_ context: String, _ id: String) throws -> CheckoutTicket {
        guard let r=try db.rows("SELECT id,context_id,operation_id,product_id,config_id,offer_fingerprint,generation,deadline,state FROM checkout_attempts WHERE context_id=? AND id=?",[context,id],limit:1).first,
              let i=r[0],let c=r[1],let o=r[2],let p=r[3],let f=r[4],let h=r[5],let s=r[8] else { throw StorageFault.constraint }
        return CheckoutTicket(id:i,context:c,operation:o,product:p,config:f,offer:h,generation:try number(r[6]),deadline:try number(r[7]),state:s)
    }
    private func event(_ t: CheckoutTicket,_ now: Int64,_ revision: Int64) throws {
        try db.execute("INSERT INTO event_outbox VALUES(?,?,?,'checkoutChanged',?,?,?)",[String(revision),UUID().uuidString.lowercased(),t.context,t.id,"{\"state\":\"\(t.state)\"}",String(now)])
    }
    func prepare(context: String, operation: String, product: String, config: String, offer: String, now: Int64, deadline: Int64) throws -> CheckoutTicket {
        guard [context,operation,product,config].allSatisfy(valid), offer.utf8.count==64,offer.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}), now>=0,now<=9_007_199_254_740_991,deadline>=0,deadline<=9_007_199_254_740_991 else { throw StorageFault.constraint }
        var result: CheckoutTicket?
        do { try LedgerRepository(db).write { rev in
            if let old=try db.rows("SELECT id FROM checkout_attempts WHERE context_id=? AND operation_id=?",[context,operation],limit:1).first?[0] {
                let t=try read(context,old); guard t.product==product,t.config==config,t.offer==offer else { throw StorageFault.constraint }; throw ExistingCheckout(ticket:t)
            }
            guard deadline>now else { throw StorageFault.constraint }
            guard try db.rows("SELECT p.id FROM product_definitions p JOIN config_revisions f ON f.id=p.config_id AND f.context_id=p.context_id JOIN contexts c ON c.id=p.context_id AND c.config_hash=f.hash WHERE p.context_id=? AND p.id=? AND p.config_id=?",[context,product,config],limit:1).count==1 else { throw StorageFault.constraint }
            // Conservative global gate: an unresolved attempt can still own the host presentation.
            guard try db.rows("SELECT id FROM checkout_attempts WHERE state IN ('unknown','prepared','presentationAuthorized','mayHaveSubmitted','pending','submissionUnknown') LIMIT 1",[],limit:1).isEmpty else { throw StorageFault.constraint }
            let id=UUID().uuidString.lowercased()
            try db.execute("INSERT INTO checkout_attempts(id,context_id,product_id,offer_fingerprint,state,operation_id,generation,submission_boundary,created_at,deadline,config_id) VALUES(?,?,?,?,'prepared',?,1,0,?,?,?)",[id,context,product,offer,operation,String(now),String(deadline),config])
            let t=try read(context,id); try event(t,now,rev); result=t
        } } catch let e as ExistingCheckout { return e.ticket }
        guard let result=result else { throw StorageFault.corrupt }; return result
    }
    private struct ExistingCheckout: Error { let ticket: CheckoutTicket }
    func current(context: String,id: String) throws -> CheckoutTicket { try read(context,id) }
    private func change(_ ticket: CheckoutTicket, now: Int64, next: String, boundary: Bool, prelaunch: Bool = false, validate: (() throws -> Bool)? = nil, resolution: String? = nil) throws -> CheckoutTicket {
        guard now>=0,now<=9_007_199_254_740_991,ticket.generation<9_007_199_254_740_991 else { throw StorageFault.constraint }
        var result: CheckoutTicket?
        try LedgerRepository(db).write { rev in
            guard try read(ticket.context,ticket.id)==ticket else { throw StorageFault.constraint }
            if prelaunch {
                guard now<ticket.deadline,try db.rows("SELECT f.id FROM config_revisions f JOIN contexts c ON c.id=f.context_id AND c.config_hash=f.hash WHERE f.id=? AND f.context_id=?",[ticket.config,ticket.context],limit:1).count==1 else { throw StorageFault.constraint }
            }
            if let validate=validate { guard try validate() else { throw StorageFault.constraint } }
            try db.execute("UPDATE checkout_attempts SET state=?,generation=generation+1,submission_boundary=? WHERE id=? AND context_id=? AND generation=?",[next,boundary ? "1":"0",ticket.id,ticket.context,String(ticket.generation)])
            let t=try read(ticket.context,ticket.id)
            if let tx=resolution {
                // Immutable history link, not a prunable outbox-only association. A store identity can resolve only one checkout.
                try db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,evidence_ref,status,observed_at,source_version,created_revision) SELECT ?,context_id,id,'checkoutResolution',store_identity_digest,evidence_ref,verification_state,?,source_revision,? FROM transactions WHERE context_id=? AND id=?",[t.id,String(now),String(rev),t.context,tx])
            }
            try event(t,now,rev); result=t
        }
        guard let result=result else { throw StorageFault.corrupt }; return result
    }
    func authorize(_ ticket: CheckoutTicket,now: Int64,freshOffer: String,hostEligible: Bool) throws -> CheckoutTicket {
        guard ticket.state=="prepared",hostEligible,freshOffer==ticket.offer else { throw StorageFault.constraint }
        return try change(ticket,now:now,next:"presentationAuthorized",boundary:false,prelaunch:true)
    }
    /// Commit BEFORE calling native purchase. No retry of this transition is dispatch authority.
    func markMayHaveSubmitted(_ ticket: CheckoutTicket,now: Int64,hostEligible: Bool,freshOffer: String) throws -> CheckoutTicket {
        guard ticket.state=="presentationAuthorized",hostEligible,freshOffer==ticket.offer else { throw StorageFault.constraint }
        return try change(ticket,now:now,next:"mayHaveSubmitted",boundary:true,prelaunch:true)
    }
    /// Cancellation only from a correlated definitive store callback; timeout/host loss is uncertain.
    /// Verified resolution must be supplied by the trusted native adapter, not a Dart flag.
    func observe(_ t: CheckoutTicket,now: Int64,outcome: CheckoutOutcome,resolvedTransaction: String? = nil, verifiedResolution: (() throws -> Bool)? = nil) throws -> CheckoutTicket {
        let before=["prepared","presentationAuthorized"].contains(t.state), after=["mayHaveSubmitted","pending","submissionUnknown"].contains(t.state)
        switch outcome {
        case .localAbandon:
            guard before else { throw StorageFault.constraint }; return try change(t,now:now,next:"failedBeforeSubmission",boundary:false)
        case .storeCancelled:
            guard t.state=="mayHaveSubmitted" else { throw StorageFault.constraint }; return try change(t,now:now,next:"cancelledConfirmed",boundary:true)
        case .pending:
            guard after else { throw StorageFault.constraint }; return try change(t,now:now,next:"pending",boundary:true)
        case .uncertain:
            guard after else { throw StorageFault.constraint }; return try change(t,now:now,next:"submissionUnknown",boundary:true)
        case .verifiedResolved:
            guard after,let tx=resolvedTransaction,valid(tx),let proof=verifiedResolution else { throw StorageFault.constraint }
            return try change(t,now:now,next:"resolved",boundary:true,validate:{
                guard let ref=try self.db.rows("SELECT t.evidence_ref FROM transactions t JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id JOIN store_products p ON p.id=i.store_product_id AND p.context_id=i.context_id WHERE t.context_id=? AND t.id=? AND t.purchase_state='purchased' AND t.verification_state IN ('locallyVerified','serverVerified') AND p.definition_id=? AND p.config_id=? AND t.evidence_ref IS NOT NULL LIMIT 1",[t.context,tx,t.product,t.config],limit:1).first?[0] else { return false }
                _=try EvidenceReference(wire:ref); return try proof()
            },resolution:tx)
        }
    }
    func recoverExpired(_ t: CheckoutTicket,now: Int64) throws -> CheckoutTicket {
        guard now>=t.deadline else { throw StorageFault.constraint }
        if ["prepared","presentationAuthorized"].contains(t.state) { return try observe(t,now:now,outcome:.localAbandon) }
        if t.state=="mayHaveSubmitted" { return try observe(t,now:now,outcome:.uncertain) }
        return try read(t.context,t.id) // pending/unknown remains unresolved; no automatic repurchase
    }
}
