import Foundation
#if canImport(StoreKit) && canImport(CryptoKit) && os(iOS)
import StoreKit
import CryptoKit
#endif

/// Native-only verified claims. Never decoded from a Flutter request.
struct VerifiedStoreObservation {
    let binding: EvidenceBinding, proof: Data, items: [ObservedItem]
    let state: String, sourceVersion: Int64, purchasedAt: Int64
    let revokedAt: Int64?
    let verifiedKind: String
    let ownership: String
    fileprivate init(binding: EvidenceBinding, proof: Data, items: [ObservedItem], state: String, sourceVersion: Int64, purchasedAt: Int64, revokedAt: Int64?, verifiedKind: String = "unknown", ownership: String = "purchased") {
        self.binding = binding; self.proof = proof; self.items = items; self.state = state; self.sourceVersion = sourceVersion; self.purchasedAt = purchasedAt; self.revokedAt = revokedAt; self.verifiedKind = verifiedKind; self.ownership = ownership
    }
    #if canImport(StoreKit) && canImport(CryptoKit) && os(iOS)
    static func apple(_ result: VerificationResult<Transaction>, binding: EvidenceBinding, expectedAccountToken: UUID?, familyRecipientAuthorized: Bool = false) throws -> VerifiedStoreObservation {
        let proof = try StoreKitEvidenceClaims.proof(result, binding: binding, expectedAccountToken: expectedAccountToken, familyRecipientAuthorized: familyRecipientAuthorized)
        guard case .verified(let tx) = result else { throw EvidenceFault.mismatch }
        let signed = tx.signedDate.timeIntervalSince1970 * 1000, purchased = tx.purchaseDate.timeIntervalSince1970 * 1000
        guard signed.isFinite, purchased.isFinite, signed >= 0, purchased >= 0, signed < 9_007_199_254_740_991, purchased < 9_007_199_254_740_991 else { throw EvidenceFault.invalid }
        let revoked = tx.revocationDate.map { $0.timeIntervalSince1970 * 1000 }
        if let revoked = revoked { guard revoked.isFinite, revoked >= 0, revoked < 9_007_199_254_740_991 else { throw EvidenceFault.invalid } }
        return VerifiedStoreObservation(binding: binding, proof: proof, items: [ObservedItem(sku: tx.productID, quantity: tx.purchasedQuantity)], state: revoked == nil ? "purchased" : "revoked", sourceVersion: Int64(signed), purchasedAt: Int64(purchased), revokedAt: revoked.map { Int64($0) }, verifiedKind: tx.productType == .nonConsumable ? "nonConsumable" : tx.productType == .consumable ? "consumable" : tx.productType == .autoRenewable ? "autoRenewing" : tx.productType == .nonRenewable ? "nonRenewing" : "unknown", ownership: tx.ownershipType == .familyShared ? "familyShared" : "purchased")
    }
    #endif
    #if PSDK_TESTING
    static func synthetic(binding: EvidenceBinding, proof: Data, items: [ObservedItem], state: String, version: Int64, purchasedAt: Int64 = 1, verifiedKind: String = "unknown", ownership: String = "purchased") -> VerifiedStoreObservation {
        VerifiedStoreObservation(binding: binding, proof: proof, items: items, state: state, sourceVersion: version, purchasedAt: purchasedAt, revokedAt: state == "revoked" ? version : nil, verifiedKind: verifiedKind, ownership: ownership)
    }
    #endif
}
struct ObservedItem { let sku: String; let quantity: Int }
struct IngestionResult: Equatable { let disposition: String; let transactionId: String?; let revision: Int64 }
private struct DuplicateObservation: Error { let result: IngestionResult }

/// Pure local-source transition. No timestamp from the host clock is an authority.
/// A terminal or server-verified state cannot be restored by local proof.
enum ObservationTransition {
    static func accepts(currentState: String?, verification: String?, currentVersion: Int64, incoming: String, version: Int64) -> Bool {
        guard incoming == "purchased" || incoming == "revoked", version >= 0 else { return false }
        if verification == "serverVerified" || ["revoked", "refunded", "expired"].contains(currentState ?? "") { return false }
        if verification != "locallyVerified" { return true }
        return version > currentVersion
    }
}

/// Executor-only: proof persistence, observation, transaction, items, delivery intent and outbox
/// share one SQL writer transaction. No storefront/network calls inside it.
final class TransactionReducer {
    private let db: SQLiteStorage, evidence: ProtectedEvidence
    private let sha256: (Data) throws -> String
    init(db: SQLiteStorage, evidence: ProtectedEvidence, sha256: @escaping (Data) throws -> String) { self.db = db; self.evidence = evidence; self.sha256 = sha256 }
    #if canImport(CryptoKit) && os(iOS)
    convenience init(db: SQLiteStorage, evidence: ProtectedEvidence) {
        self.init(db: db, evidence: evidence, sha256: { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() })
    }
    #endif
    private func key(_ parts: [String]) throws -> String {
        var bytes = Data("psdk-ingestion-v1|".utf8)
        for part in parts { bytes.append(contentsOf: "\(part.utf8.count):".utf8); bytes.append(contentsOf: part.utf8) }
        return try sha256(bytes)
    }
    private func context(_ b: EvidenceBinding) throws -> [String?] {
        _ = try b.prefix()
        guard let row = try db.rows("SELECT app_id,provider,environment,subject_ref,config_hash FROM contexts WHERE id=?", [b.contextId], limit: 1).first,
              zip(row.prefix(4),[b.appId,b.provider,b.environment,b.subjectRef]).allSatisfy({ $0.0.map { Data($0.utf8) } == Data($0.1.utf8) }) else { throw EvidenceFault.mismatch }
        return row
    }
    private func existing(_ b: EvidenceBinding) throws -> [String?]? {
        let row = try db.rows("SELECT id,context_id,purchase_state,verification_state,source_revision FROM transactions WHERE store_identity_digest=?", [b.identityDigest], limit: 1).first
        if let row = row, row[1] != b.contextId { throw EvidenceFault.mismatch }; return row
    }
    private func duplicate(_ b: EvidenceBinding, event: String) throws {
        if let row = try db.rows("SELECT transaction_id,created_revision FROM observations WHERE context_id=? AND source='nativeStore' AND source_event_key=?", [b.contextId,event], limit: 1).first {
            guard let rev = Int64(row[1] ?? "") else { throw StorageFault.corrupt }
            throw DuplicateObservation(result: IngestionResult(disposition: "duplicate", transactionId: row[0], revision: rev))
        }
    }
    private func append(_ b: EvidenceBinding, tx: String?, event: String, ref: String?, status: String, version: Int64, now: Int64, revision: Int64) throws {
        try db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,evidence_ref,status,observed_at,source_version,created_revision) VALUES(?,?,?,'nativeStore',?,?,?,?,?,?)", [UUID().uuidString.lowercased(),b.contextId,tx,event,ref,status,String(now),String(version),String(revision)])
    }
    private func outbox(_ b: EvidenceBinding, tx: String?, event: String, disposition: String, now: Int64, revision: Int64) throws {
        // Payload contains fixed diagnostic codes only; proof and raw SKU never appear.
        try db.execute("INSERT INTO event_outbox(revision,event_id,context_id,type,entity_ref,payload_json,created_at) VALUES(?,?,?,'transactionObservation',?,?,?)", [String(revision),try key([b.contextId,event]),b.contextId,tx ?? b.identityDigest,"{\"disposition\":\"\(disposition)\"}",String(now)])
    }
    /// Untrusted hints never reserve a new canonical transaction identity or mutate ownership.
    func recordHint(binding b: EvidenceBinding, status: String, now: Int64) throws -> IngestionResult {
        guard ["pending","rejected","unavailable"].contains(status), now >= 0 else { throw StorageFault.constraint }
        let event = try key(["hint",b.identityDigest,status]); var result: IngestionResult?
        do { try LedgerRepository(db).write { revision in
            _ = try context(b); let tx = try existing(b)?[0]; try duplicate(b,event:event)
            try append(b,tx:tx,event:event,ref:nil,status:status,version:0,now:now,revision:revision)
            try outbox(b,tx:tx,event:event,disposition:status,now:now,revision:revision)
            result = IngestionResult(disposition:status,transactionId:tx,revision:revision)
        } } catch let duplicate as DuplicateObservation { return duplicate.result }
        guard let result = result else { throw StorageFault.corrupt }; return result
    }
    func ingest(_ claim: VerifiedStoreObservation, now: Int64,
                onPermanent: ((String) throws -> Void)? = nil) throws -> IngestionResult {
        let result = try reduce(claim, now:now)
        if claim.verifiedKind == "nonConsumable", claim.state == "purchased",
           result.disposition != "stale", let tx = result.transactionId {
            try onPermanent?(tx)
        }
        return result
    }

    private func reduce(_ claim: VerifiedStoreObservation, now: Int64) throws -> IngestionResult {
        let b = claim.binding; _ = try b.prefix()
        guard now >= 0, claim.purchasedAt >= 0, claim.sourceVersion >= 0, ["purchased","revoked"].contains(claim.state),
              (1...128).contains(claim.items.count), claim.items.allSatisfy({ (1...2147483647).contains($0.quantity) }),
              Set(claim.items.map { Data($0.sku.utf8) }) == Set(b.products.map { Data($0.utf8) }), claim.items.count == b.products.count else { throw EvidenceFault.mismatch }
        guard ["purchased","familyShared"].contains(claim.ownership), claim.ownership != "familyShared" || (b.provider == "apple" && claim.verifiedKind == "nonConsumable" && claim.items.count == 1 && claim.items[0].quantity == 1) else { throw EvidenceFault.mismatch }
        let event = try key(["verified", b.identityDigest, try sha256(claim.proof)])
        var result: IngestionResult?
        do { try LedgerRepository(db).write { revision in
            let ctx = try context(b); let prior = try existing(b)
            if b.provider == "apple", let priorId = prior?[0] {
                let old = try db.rows("SELECT ownership FROM apple_ownership WHERE context_id=? AND transaction_id=?",[b.contextId,priorId],limit:1).first?[0]
                guard old == claim.ownership || (old == nil && claim.ownership == "purchased") else { throw EvidenceFault.mismatch }
            }
            try duplicate(b,event:event)
            let accepted = ObservationTransition.accepts(currentState: prior?[2], verification: prior?[3], currentVersion: Int64(prior?[4] ?? "") ?? 0, incoming: claim.state, version: claim.sourceVersion)
            let tx = prior?[0] ?? UUID().uuidString.lowercased()
            if accepted, prior != nil {
                let oldItems = try db.rows("SELECT item_identity_digest,quantity FROM transaction_items WHERE transaction_id=?", [tx], limit:128)
                let expectedItems = try claim.items.map { [try key(["item",b.identityDigest,$0.sku]),String($0.quantity)] }
                if !oldItems.isEmpty {
                    guard oldItems.count == expectedItems.count, oldItems.allSatisfy({ row in expectedItems.contains(where: { $0.map(Optional.some) == row }) }) else { throw EvidenceFault.mismatch }
                }
            }
            let ref = try evidence.insert(binding:b,proof:claim.proof)
            guard try evidence.load(ref,binding:b) == claim.proof else { throw EvidenceFault.corrupt }
            if accepted {
                if prior == nil {
                    try db.execute("INSERT INTO transactions(id,context_id,app_id,provider,environment,store_identity_digest,purchase_state,verification_state,completion_state,evidence_ref,purchased_at,source_revision,observed_at,created_revision) VALUES(?,?,?,?,?,?,?,'locallyVerified','notEligible',?,?,?,?,?)", [tx,b.contextId,b.appId,b.provider,b.environment,b.identityDigest,claim.state,ref.wire,String(claim.purchasedAt),String(claim.sourceVersion),String(now),String(revision)])
                } else {
                    try db.execute("UPDATE transactions SET purchase_state=?,verification_state='locallyVerified',evidence_ref=?,purchased_at=?,source_revision=?,observed_at=? WHERE id=? AND context_id=?", [claim.state,ref.wire,String(claim.purchasedAt),String(claim.sourceVersion),String(now),tx,b.contextId])
                }
                if b.provider == "apple" {
                    try db.execute("INSERT OR IGNORE INTO apple_ownership(context_id,transaction_id,ownership) VALUES(?,?,?)",[b.contextId,tx,claim.ownership])
                }
                for item in claim.items {
                    let identity = try key(["item",b.identityDigest,item.sku])
                    // Resolve only an unambiguous SKU in the active config; no offer guessing.
                    let mapped = try db.rows("SELECT s.id,d.kind,d.delivery_policy,s.base_plan,s.purchase_option FROM store_products s JOIN product_definitions d ON d.context_id=s.context_id AND d.id=s.definition_id JOIN config_revisions c ON c.id=s.config_id AND c.context_id=s.context_id WHERE s.context_id=? AND s.provider=? AND s.sku=? AND c.hash=? LIMIT 2", [b.contextId,b.provider,item.sku,ctx[4]], limit:2)
                    let mapping = mapped.count == 1 && mapped[0][3] == "" && mapped[0][4] == "" ? mapped.first : nil
                    let old = try db.rows("SELECT id,quantity,verified_kind FROM transaction_items WHERE transaction_id=? AND item_identity_digest=?",[tx,identity],limit:1).first
                    if let old = old {
                        guard old[1] == String(item.quantity) else { throw EvidenceFault.mismatch }
                        if claim.verifiedKind == "nonConsumable", old[2] == "unknown" {
                            try db.execute("UPDATE transaction_items SET verified_kind='nonConsumable',effective_from=? WHERE id=? AND context_id=?", [String(claim.purchasedAt),old[0],b.contextId])
                        }
                    } else {
                        let itemId = UUID().uuidString.lowercased()
                        // Only a native verified claim can establish product kind.
                        try db.execute("INSERT INTO transaction_items(id,context_id,transaction_id,item_identity_digest,store_product_id,quantity,verified_kind,effective_from) VALUES(?,?,?,?,?,?,?,?)", [itemId,b.contextId,tx,identity,mapping?[0],String(item.quantity),claim.verifiedKind,claim.verifiedKind == "nonConsumable" ? String(claim.purchasedAt) : nil])
                        // An internal, non-authorizing intent; policy/mapping approval is PSDK-12.
                        if claim.state == "purchased", mapping != nil {
                            try db.execute("INSERT INTO delivery_records(id,context_id,item_id,benefit_key,quantity,state,idempotency_key,mapping_version,created_at) VALUES(?,?,?,?,?,'unknown',?,1,?)", [UUID().uuidString.lowercased(),b.contextId,itemId,claim.verifiedKind == "consumable" && mapping?[1] == "consumable" ? "consumableUnits" : "pendingPolicy",String(item.quantity),try key(["intent",identity]),String(now)])
                        }
                    }
                }
                // Revocation is transaction-scoped. Projection is marked unknown until PSDK-12 evaluates other grants.
                if claim.state == "revoked", let revokedAt = claim.revokedAt {
                    try db.execute("UPDATE entitlement_grants SET status='revoked',revoked_at=?,source_version=? WHERE context_id=? AND item_id IN (SELECT id FROM transaction_items WHERE context_id=? AND transaction_id=?) AND status<>'revoked' AND authority='nativeStore' AND source_version<=?", [String(revokedAt),String(claim.sourceVersion),b.contextId,b.contextId,tx,String(claim.sourceVersion)])
                    let affected = "SELECT d.entitlement_key FROM entitlement_grants g JOIN entitlement_definitions d ON d.id=g.definition_id AND d.context_id=g.context_id WHERE g.context_id=? AND g.authority='nativeStore' AND g.status='revoked' AND g.source_version=? AND g.revoked_at=? AND g.item_id IN (SELECT id FROM transaction_items WHERE context_id=? AND transaction_id=?)"
                    let affectedArgs = [b.contextId,String(claim.sourceVersion),String(revokedAt),b.contextId,tx]
                    try db.execute("INSERT INTO entitlement_history(id,context_id,entitlement_key,from_state,to_state,reason,revision,occurred_at) SELECT lower(hex(randomblob(16))),context_id,entitlement_key,status,'unknown','reprojectionRequired',?,? FROM entitlements WHERE context_id=? AND status<>'unknown' AND entitlement_key IN (" + affected + ")", [String(revision),String(now),b.contextId] + affectedArgs)
                    try db.execute("UPDATE entitlements SET status='unknown',computed_revision=?,freshness='unknown',reason_code='reprojectionRequired' WHERE context_id=? AND entitlement_key IN (" + affected + ")", [String(revision),b.contextId] + affectedArgs)
                    try db.execute("UPDATE completion_jobs SET state=CASE WHEN state='inFlight' AND last_error='dispatchReserved' THEN 'uncertain' ELSE 'blocked' END,owner=NULL,lease_until=NULL,lease_epoch=lease_epoch+1,last_error='transactionRevoked' WHERE context_id=? AND transaction_id=? AND state NOT IN ('completed','blocked','uncertain')", [b.contextId,tx])
                    try db.execute("UPDATE transactions SET completion_state=CASE WHEN completion_state='uncertain' OR EXISTS(SELECT 1 FROM completion_jobs j WHERE j.context_id=transactions.context_id AND j.transaction_id=transactions.id AND j.state='uncertain') THEN 'uncertain' ELSE 'blocked' END WHERE id=? AND completion_state<>'completed'",[tx])
                }
            }
            let disposition = accepted ? claim.state : "stale"
            try append(b,tx:tx,event:event,ref:ref.wire,status:accepted ? "locallyVerified" : "stale",version:claim.sourceVersion,now:now,revision:revision)
            try outbox(b,tx:tx,event:event,disposition:disposition,now:now,revision:revision)
            result = IngestionResult(disposition:disposition,transactionId:tx,revision:revision)
        } } catch let duplicate as DuplicateObservation { return duplicate.result }
        guard let result = result else { throw StorageFault.corrupt }; return result
    }
}
