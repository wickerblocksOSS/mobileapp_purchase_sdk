#if canImport(StoreKit) && (os(iOS) || (os(Linux) && PSDK_CATALOG_HOST_TEST))
import Foundation
import StoreKit
#if canImport(CryptoKit)
import CryptoKit
#endif
#if os(iOS)
import UIKit

@available(iOS 15.0, *)
@MainActor enum AppleSubscriptionUI {
    static func present(in scene:UIWindowScene,redeem:Bool) async throws {
        #if targetEnvironment(macCatalyst)
        throw EvidenceFault.unavailable
        #else
        guard scene.activationState == .foregroundActive,
              scene.windows.contains(where:{$0.isKeyWindow}),
              !ProcessInfo.processInfo.isiOSAppOnMac else {throw EvidenceFault.unavailable}
        if redeem {
            guard #available(iOS 16.0,*) else {throw EvidenceFault.unavailable}
            try await AppStore.presentOfferCodeRedeemSheet(in:scene)
        } else {
            try await AppStore.showManageSubscriptions(in:scene)
        }
        #endif
    }
}
#endif

/// StoreKit status is a native result, not a caller-provided wire payload.
/// Both signed components must be verified. The signed dates, not query time,
/// order observations. No inferred grace, renewal, or upgrade dates.
struct AppleSubscriptionStatus {
    let result: VerificationResult<Transaction>
    let state: String, start: Int64, signed: Int64, paid: Int64?, grace: Int64?, renew: Bool?
    let renewalProof: String?
    static func millis(_ date: Date) throws -> Int64 {
        let n=date.timeIntervalSince1970*1000
        guard n.isFinite,n>=0,n<9_007_199_254_740_991 else { throw EvidenceFault.invalid }
        return Int64(n)
    }
    @available(iOS 16.0, *)
    static func auto(_ status: Product.SubscriptionInfo.Status, group: String) throws -> Self {
        guard case .verified(let tx)=status.transaction, case .verified(let renewal)=status.renewalInfo,
              tx.productType == .autoRenewable, tx.ownershipType == .purchased, tx.purchasedQuantity==1,
              !group.isEmpty, tx.subscriptionGroupID==group, tx.originalID==renewal.originalTransactionID,
              tx.productID==renewal.currentProductID, tx.environment==renewal.environment else { throw EvidenceFault.mismatch }
        let start=try millis(tx.purchaseDate), signed=max(try millis(tx.signedDate),try millis(renewal.signedDate))
        guard let expiry=tx.expirationDate else { throw EvidenceFault.invalid }
        let paid=try millis(expiry)
        guard paid>start,signed>=start else { throw EvidenceFault.invalid }
        let state: String, grace: Int64?
        if let date=tx.revocationDate { guard try millis(date)<=signed else { throw EvidenceFault.invalid };state="revoked";grace=nil }
        else if tx.isUpgraded { state="expired"; grace=nil }
        else if status.state == .subscribed { guard !renewal.isInBillingRetry else { throw EvidenceFault.mismatch };state=renewal.willAutoRenew ? "active":"cancelled"; grace=nil }
        else if status.state == .expired { state="expired"; grace=nil }
        else if status.state == .inBillingRetryPeriod { guard renewal.isInBillingRetry else { throw EvidenceFault.mismatch }; state="billingRetry"; grace=nil }
        else if status.state == .inGracePeriod {
            guard renewal.isInBillingRetry, let date=renewal.gracePeriodExpirationDate else { throw EvidenceFault.mismatch }
            let end=try millis(date); guard end>paid else { throw EvidenceFault.invalid }; state="grace"; grace=end
        } else if status.state == .revoked { throw EvidenceFault.mismatch } // require signed revocation date
        else { throw EvidenceFault.unavailable }
        let proof=status.renewalInfo.jwsRepresentation
        guard !proof.isEmpty,proof.utf8.count<=ProtectedEvidence.maxProof else { throw EvidenceFault.invalid }
        return Self(result:status.transaction,state:state,start:start,signed:signed,paid:paid,grace:grace,renew:renewal.willAutoRenew,renewalProof:proof)
    }
    static func term(_ result: VerificationResult<Transaction>, duration: Int64) throws -> Self {
        guard case .verified(let tx)=result, tx.productType == .nonRenewable, tx.ownershipType == .purchased, tx.purchasedQuantity==1 else { throw EvidenceFault.mismatch }
        let start=try millis(tx.purchaseDate), signed=try millis(tx.signedDate)
        guard signed>=start,let end=SubscriptionProjection.fixedTermEnd(start:start,durationMs:duration),end<=9_007_199_254_740_991 else { throw EvidenceFault.invalid }
        return Self(result:result,state:tx.revocationDate == nil ? "active":"revoked",start:start,signed:signed,paid:end,grace:nil,renew:false,renewalProof:nil)
    }
}

/// Protected status records use the immutable observation reference table, so existing
/// orphan collection preserves both transaction and renewal evidence. The stored fields
/// are integrity-bound to the protected record. This is not fresh signature revalidation.
final class AppleSubscriptionEvidence {
    private let db: SQLiteStorage, evidence: ProtectedEvidence, sha: (Data) throws -> String
    init(db: SQLiteStorage,evidence: ProtectedEvidence,sha: @escaping (Data) throws -> String) { self.db=db; self.evidence=evidence; self.sha=sha }
    private func origin(_ fact: SubscriptionFact) throws -> (String,EvidenceBinding,String,String)? {
        guard let row=try db.rows("SELECT t.id,t.app_id,t.environment,c.subject_ref,t.store_identity_digest,s.sku,t.source_revision,t.evidence_ref FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN contexts c ON c.id=t.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id WHERE i.context_id=? AND i.id=? AND t.provider='apple'",[fact.context,fact.item],limit:1).first, row.allSatisfy({$0 != nil}) else { return nil }
        return (row[0]!,EvidenceBinding(contextId:fact.context,appId:row[1]!,provider:"apple",environment:row[2]!,subjectRef:row[3]!,identityDigest:row[4]!,products:[row[5]!]),row[6]!,row[7]!)
    }
    static func signedBytes(_ status: AppleSubscriptionStatus, claim: VerifiedStoreObservation) throws -> Data {
        // JSONEncoder avoids delimiter ambiguity; base64 only inside protected storage.
        try JSONEncoder().encode([claim.proof.base64EncodedString(),status.renewalProof ?? "",String(claim.sourceVersion)])
    }
    private func eventKey(_ fact: SubscriptionFact) throws -> String { try sha(JSONEncoder().encode(fact.fields)) }
    func persist(_ fact: SubscriptionFact, signed: Data, revision: Int64) throws {
        guard let (tx,binding,_,_)=try origin(fact),try sha(signed)==fact.proofDigest else { throw EvidenceFault.mismatch }
        let record=try JSONEncoder().encode([try JSONEncoder().encode(fact.fields).base64EncodedString(),signed.base64EncodedString()])
        let ref=try evidence.insert(binding:binding,proof:record)
        try db.execute("INSERT INTO observations(id,context_id,transaction_id,source,source_event_key,evidence_ref,status,observed_at,source_version,created_revision) VALUES(?,?,?,'appleSubscription',?,?,'locallyVerified',?,?,?)",[UUID().uuidString.lowercased(),fact.context,tx,try eventKey(fact),ref.wire,String(fact.verifiedAt),String(fact.version),String(revision)])
    }
    func matches(_ fact: SubscriptionFact) throws -> Bool {
        guard let (tx,binding,version,transactionRef)=try origin(fact),let ref=try db.rows("SELECT evidence_ref FROM observations WHERE context_id=? AND transaction_id=? AND source='appleSubscription' AND source_event_key=? AND source_version=?",[fact.context,tx,try eventKey(fact),String(fact.version)],limit:1).first?[0] else { return false }
        do {
            let bytes=try evidence.load(EvidenceReference(wire:ref),binding:binding)
            let fields=try JSONDecoder().decode([String].self,from:bytes)
            guard fields.count==2,let encoded=Data(base64Encoded:fields[0]),let signed=Data(base64Encoded:fields[1]),try JSONDecoder().decode([String?].self,from:encoded)==fact.fields else { return false }
            guard try sha(signed)==fact.proofDigest else { return false }
            let claims=try JSONDecoder().decode([String].self,from:signed)
            guard claims.count==3,claims[2]==version,let transactionProof=Data(base64Encoded:claims[0]) else { return false }
            return try evidence.load(EvidenceReference(wire:transactionRef),binding:binding)==transactionProof
        } catch is EvidenceFault { return false } catch is DecodingError { return false }
    }
}

/// Internal coordinator. Scope and policy are trusted native inputs, never Dart maps.
/// The duration provider must return an immutable policy pinned to the item's config.
@MainActor final class AppleSubscriptions {
    typealias Duration = (SQLiteStorage,String,String) throws -> Int64?
    private let db: SQLiteStorage, evidence: ProtectedEvidence, scope: ApplePurchaseScope
    private let claim: ApplePermanentPurchases.Claim, sha: (Data) throws -> String, authorized: () -> Bool, duration: Duration
    private var busy=false
    init(db: SQLiteStorage,evidence: ProtectedEvidence,scope: ApplePurchaseScope,claim: @escaping ApplePermanentPurchases.Claim,sha: @escaping (Data) throws -> String,authorized: @escaping () -> Bool,duration: @escaping Duration) {
        self.db=db;self.evidence=evidence;self.scope=scope;self.claim=claim;self.sha=sha;self.authorized=authorized;self.duration=duration
    }
    private func work<T>(_ body: @escaping (SQLiteStorage) throws -> T) async throws -> T { try await withCheckedThrowingContinuation { c in db.perform(body){c.resume(with:$0)} } }
    private func enter() throws { guard !busy,authorized() else { throw StorageFault.constraint };busy=true }
    /// Catalog group discovery uses a fresh configured product, and never treats
    /// empty status coverage as a revocation. Group results may include other SKUs.
    func refreshAuto(sku: String,policy: GrantPolicy,time: GrantTime) async throws -> AppleRecoveryReport {
        try enter();defer { busy=false }
        let scope=self.scope
        try await work { s in try ApplePermanentPurchases.checkScope(s,scope);guard try ApplePermanentPurchases.mapped(s,scope,sku,kind:"autoRenewing") else { throw StorageFault.constraint } }
        guard #available(iOS 16.0, *) else { throw EvidenceFault.unavailable }
        let products=try await Product.products(for:[sku])
        guard products.count==1,let p=products.first,p.id==sku,p.type == .autoRenewable,let sub=p.subscription else { throw AppleCatalogFault.invalidProduct }
        let statuses=try await sub.status
        var count=0,rejected=0
        for status in statuses.prefix(128) {
            guard authorized() else { throw StorageFault.constraint }
            do { try await ingest(AppleSubscriptionStatus.auto(status,group:sub.subscriptionGroupID),policy:policy,time:time);count+=1 }
            catch { rejected+=1 }
        }
        return AppleRecoveryReport(ingested:count,rejected:rejected,truncated:statuses.count>128)
    }
    /// Non-renewing history must be enumerated independently of currentEntitlements.
    func recoverTerms(policy: GrantPolicy,time: GrantTime) async throws -> AppleRecoveryReport {
        try enter();defer { busy=false }
        var count=0,rejected=0,seen=0,truncated=false
        let scope=self.scope,duration=self.duration
        for await result in Transaction.all {
            guard authorized() else { throw StorageFault.constraint }
            if seen==128 { truncated=true;break };seen+=1
            guard case .verified(let tx)=result,tx.productType == .nonRenewable else { continue }
            do {
                let term=try await work { s -> Int64 in
                    try ApplePermanentPurchases.checkScope(s,scope)
                    guard try ApplePermanentPurchases.mapped(s,scope,tx.productID,kind:"nonRenewing"),let n=try duration(s,scope.config,tx.productID) else { throw StorageFault.constraint };return n
                }
                try await ingest(AppleSubscriptionStatus.term(result,duration:term),policy:policy,time:time);count+=1
            } catch { rejected+=1 }
        }
        return AppleRecoveryReport(ingested:count,rejected:rejected,truncated:truncated)
    }
    private func ingest(_ status: AppleSubscriptionStatus,policy: GrantPolicy,time: GrantTime) async throws {
        guard authorized(),case .verified(let tx)=status.result,tx.appAccountToken==scope.accountToken,tx.ownershipType == .purchased else { throw EvidenceFault.mismatch }
        let c=try claim(status.result,scope), scope=self.scope,sha=self.sha,evidence=self.evidence,duration=self.duration
        let kind=tx.productType == .autoRenewable ? "autoRenewing":"nonRenewing"
        guard c.binding.contextId==scope.context,c.binding.appId==scope.appId,c.binding.provider=="apple",c.binding.environment==scope.environment,c.binding.subjectRef==scope.subject,c.binding.products==[tx.productID],c.verifiedKind==kind,c.items.count==1,c.items[0].sku==tx.productID,c.items[0].quantity==1,c.purchasedAt==status.start,c.state==(status.state=="revoked" ? "revoked":"purchased"),c.sourceVersion == (try AppleSubscriptionStatus.millis(tx.signedDate)) else { throw EvidenceFault.mismatch }
        let signed=try AppleSubscriptionEvidence.signedBytes(status,claim:c)
        let chain=try sha(LedgerIdentity.canonical(provider:"apple",appId:scope.appId,environment:scope.environment,storeId:"subscription-chain:\(tx.originalID)"))
        try await work { s in
            try ApplePermanentPurchases.checkScope(s,scope)
            guard try ApplePermanentPurchases.mapped(s,scope,tx.productID,kind:kind) else { throw StorageFault.constraint }
            // Transaction and status are two commits; missing status remains non-authorizing.
            let r=try TransactionReducer(db:s,evidence:evidence,sha256:sha).ingest(c,now:time.now)
            guard let id=r.transactionId,let row=try s.rows("SELECT i.id,p.config_id,t.evidence_ref,t.source_revision,t.purchase_state,t.verification_state FROM transaction_items i JOIN store_products p ON p.id=i.store_product_id AND p.context_id=i.context_id JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id WHERE i.context_id=? AND i.transaction_id=? AND i.verified_kind=?",[scope.context,id,kind],limit:1).first,let item=row[0],let config=row[1],let ref=row[2],row[3]==String(c.sourceVersion),row[4]==c.state,row[5]=="locallyVerified",try evidence.load(EvidenceReference(wire:ref),binding:c.binding)==c.proof else { throw EvidenceFault.mismatch }
            let fixed=kind=="nonRenewing" ? try duration(s,config,tx.productID):nil
            if kind=="nonRenewing" { guard let n=fixed,SubscriptionProjection.fixedTermEnd(start:status.start,durationMs:n)==status.paid else { throw StorageFault.constraint } }
            let fact=SubscriptionFact(context:scope.context,item:item,chain:chain,authority:"nativeStore",status:status.state,version:status.signed,start:status.start,paidUntil:status.paid,graceUntil:status.grace,effectiveAt:status.signed,verifiedAt:status.signed,autoRenew:status.renew,proofDigest:try sha(signed))
            let proofs=AppleSubscriptionEvidence(db:s,evidence:evidence,sha:sha)
            let repo=SubscriptionRepository(db:s,verify:{try proofs.matches($0)})
            if let prior=try repo.latest(scope.context,item) {
                guard prior.version<=fact.version else { throw EvidenceFault.mismatch }
                if prior.version==fact.version { guard prior==fact,try proofs.matches(fact) else { throw EvidenceFault.mismatch };return }
            }
            let engine=EntitlementEngine(db:s,verifySubscription:{ f in if f==fact {return true};return try proofs.matches(f) },fixedTermDuration:{ f in f==fact ? fixed:nil },revalidate:{_ in false})
            try engine.recordSubscription(fact,policy:policy,time:time,persistEvidence:{ revision in
                try proofs.persist(fact,signed:signed,revision:revision)
                try s.execute("UPDATE transaction_items SET effective_from=?,effective_until=? WHERE context_id=? AND id=?",[String(fact.start),fact.paidUntil.map(String.init),fact.context,fact.item])
            })
        }
    }
    #if os(iOS) && canImport(CryptoKit) && canImport(Security)
    static func native(db: SQLiteStorage,evidence: ProtectedEvidence,scope: ApplePurchaseScope,authorized: @escaping () -> Bool,duration: @escaping Duration) -> AppleSubscriptions {
        AppleSubscriptions(db:db,evidence:evidence,scope:scope,claim:{ result,scope in
            guard case .verified(let tx)=result else { throw EvidenceFault.mismatch }
            let digest=try LedgerIdentity.digest(provider:"apple",appId:scope.appId,environment:scope.environment,storeId:String(tx.id))
            let binding=EvidenceBinding(contextId:scope.context,appId:scope.appId,provider:"apple",environment:scope.environment,subjectRef:scope.subject,identityDigest:digest,products:[tx.productID])
            return try VerifiedStoreObservation.apple(result,binding:binding,expectedAccountToken:scope.accountToken)
        },sha:{ SHA256.hash(data:$0).map{String(format:"%02x",$0)}.joined() },authorized:authorized,duration:duration)
    }
    #endif
    #if os(iOS)
    /// Dismissal is not a purchase, renewal or authorization. Callers refresh separately.
    @available(iOS 15.0, *)
    func manage(scene: UIWindowScene,userAuthorized: Bool) async throws {
        guard userAuthorized else { throw StorageFault.constraint }
        try enter();defer {busy=false}
        let scope=self.scope
        try await work { try ApplePermanentPurchases.checkScope($0,scope) }
        guard authorized(),scene.activationState == .foregroundActive else { throw StorageFault.constraint }
        #if targetEnvironment(macCatalyst)
        throw EvidenceFault.unavailable
        #else
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { throw EvidenceFault.unavailable }
        try await AppStore.showManageSubscriptions(in:scene)
        #endif
    }
    #endif
}
#endif
