#if canImport(StoreKit) && (os(iOS) || (os(Linux) && PSDK_CATALOG_HOST_TEST))
import Foundation
import StoreKit
#if os(iOS)
import UIKit
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Internal native binding only. Never construct from an untrusted method-channel payload.
struct ApplePurchaseScope {
    let context: String, appId: String, environment: String, subject: String, config: String
    let accountToken: UUID?
}
struct ApplePurchaseReply {
    let ticket: CheckoutTicket
    let transaction: String?
    var verification: VerificationResult<Transaction>? = nil
}
/// Read-only bounded native store-visible scan. Never used as negative ownership evidence.
struct AppleVisibleHistoryEntry {
    let identityDigest: String, kind: String, sku: String, ownership: String, state: String
    let quantity: Int, purchasedAt: Int64
}
struct AppleVisibleHistory {
    let entries: [AppleVisibleHistoryEntry]
    let truncated: Bool
    var source: String { "storeVisible" }
    var coverage: String { "partial" }
}
struct AppleRecoveryReport {
    let ingested: Int, rejected: Int
    let truncated: Bool
    // Even successful enumeration is not authoritative negative ownership evidence.
}

/// Not registered on any public channel. A trusted native caller must establish scope,
/// explicit user authorization and live presentation authority before constructing/using it.
/// No automatic delivery, sync or finish. Journal and scheduler survive process loss.
@MainActor final class ApplePermanentPurchases {
    typealias Claim = (VerificationResult<Transaction>, ApplePurchaseScope) throws -> VerifiedStoreObservation
    private let db: SQLiteStorage, evidence: ProtectedEvidence, engine: StoreKitEngine
    private let scope: ApplePurchaseScope, claim: Claim, sha: (Data) throws -> String
    private let now: () -> Int64, authorized: () -> Bool
    private let onPermanent: ((VerifiedStoreObservation,String) throws -> Void)?
    private var busy = false
    // Trusted host must affirm recipient identity AND current ownership for positive sharing evidence.
    private let familyRecipient: ((VerificationResult<Transaction>, ApplePurchaseScope) -> Bool)?
    init(db: SQLiteStorage, evidence: ProtectedEvidence, scope: ApplePurchaseScope,
         claim: @escaping Claim, sha: @escaping (Data) throws -> String,
         now: @escaping () -> Int64, authorized: @escaping () -> Bool, deliver: ((VerifiedStoreObservation,String) throws -> Void)? = nil, pipeline: LedgerPipeline? = nil, ledgerClock: @escaping () -> GrantTime = { GrantTime(now:0,trusted:false) }, familyRecipient: ((VerificationResult<Transaction>, ApplePurchaseScope) -> Bool)? = nil) {
        self.db=db; self.evidence=evidence; self.scope=scope; self.claim=claim; self.sha=sha
        self.onPermanent=deliver ?? pipeline.map { p in { _,tx in try p.advance(tx,time:ledgerClock()) } }; self.now=now; self.authorized=authorized; self.familyRecipient=familyRecipient; self.engine = .shared
    }
    private func work<T>(_ body: @escaping (SQLiteStorage) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            db.perform(body) { continuation.resume(with: $0) }
        }
    }
    // Executor-only persisted scope check, including active config revision.
    nonisolated static func checkScope(_ s: SQLiteStorage, _ scope: ApplePurchaseScope) throws {
        guard try s.rows("SELECT c.id FROM contexts c JOIN config_revisions f ON f.context_id=c.id AND f.hash=c.config_hash WHERE c.id=? AND c.app_id=? AND c.provider='apple' AND c.environment=? AND c.subject_ref=? AND f.id=?",[scope.context,scope.appId,scope.environment,scope.subject,scope.config],limit:1).count==1 else { throw EvidenceFault.mismatch }
    }
    nonisolated static func mapped(_ s: SQLiteStorage,_ scope: ApplePurchaseScope,_ sku: String,_ definition: String? = nil, kind: String = "nonConsumable") throws -> Bool {
        let rows=try s.rows("SELECT p.id FROM store_products m JOIN product_definitions p ON p.id=m.definition_id AND p.context_id=m.context_id AND p.config_id=m.config_id WHERE m.context_id=? AND m.config_id=? AND m.provider='apple' AND m.sku=? AND m.base_plan='' AND m.purchase_option='' AND p.kind=? LIMIT 2",[scope.context,scope.config,sku,kind],limit:2)
        return rows.count==1 && (definition == nil || rows[0][0]==definition)
    }
    private func verified(_ result: VerificationResult<Transaction>, allowConsumable: Bool = false, allowSubscriptions: Bool = false, external: Bool = false) throws -> VerifiedStoreObservation {
        guard case .verified(let t)=result else { throw EvidenceFault.mismatch }
        let shared=t.ownershipType == .familyShared
        if shared {
            guard external, t.appAccountToken == nil, t.productType == .nonConsumable, familyRecipient?(result,scope) == true else { throw EvidenceFault.mismatch }
        } else {
            guard t.ownershipType == .purchased, t.appAccountToken==scope.accountToken, !external || scope.accountToken != nil else { throw EvidenceFault.mismatch }
        }
        let kind: String
        switch t.productType {
        case .nonConsumable: kind="nonConsumable"
        case .consumable where allowConsumable: kind="consumable"
        case .autoRenewable where allowSubscriptions: kind="autoRenewing"
        case .nonRenewable where allowSubscriptions: kind="nonRenewing"
        default: throw EvidenceFault.mismatch
        }
        guard t.purchasedQuantity>0, kind=="consumable" || t.purchasedQuantity==1 else { throw EvidenceFault.mismatch }
        let c=try claim(result,scope)
        guard c.binding.contextId==scope.context,c.binding.appId==scope.appId,c.binding.environment==scope.environment,c.binding.subjectRef==scope.subject,c.binding.provider=="apple",c.binding.products==[t.productID],c.verifiedKind==kind,c.ownership == (shared ? "familyShared" : "purchased"),c.items.count==1,c.items[0].sku==t.productID,c.items[0].quantity==t.purchasedQuantity else { throw EvidenceFault.mismatch }
        return c
    }
    nonisolated static func proofMatches(_ s: SQLiteStorage,_ evidence: ProtectedEvidence,_ c: VerifiedStoreObservation,_ tx: String) throws -> Bool {
        guard let r=try s.rows("SELECT evidence_ref,source_revision FROM transactions WHERE context_id=? AND id=? AND store_identity_digest=? AND purchase_state='purchased' AND verification_state='locallyVerified'",[c.binding.contextId,tx,c.binding.identityDigest],limit:1).first,let ref=r[0],r[1]==String(c.sourceVersion),c.state=="purchased" else { return false }
        return try evidence.load(EvidenceReference(wire:ref),binding:c.binding)==c.proof
    }
    private func enter() throws { guard !busy,authorized() else { throw StorageFault.constraint }; busy=true }
    /// Direct correlated callback only; restore never guesses which checkout a historical purchase belongs to.
    func purchase(operation: String, definition: String, sku: String, selection: String, deadline: Int64, quantity: Int = 1, consumable: Bool = false, subscriptionKind: String? = nil, selectedOffer: AppleOfferSelection? = nil, termDuration: ((SQLiteStorage,String,String) throws -> Int64?)? = nil) async throws -> ApplePurchaseReply {
        guard (1...10).contains(quantity), consumable || quantity == 1, subscriptionKind == nil || (!consumable && ["autoRenewing","nonRenewing"].contains(subscriptionKind!)) else { throw StorageFault.constraint }
        try enter(); defer { busy=false }
        let scope=self.scope, evidence=self.evidence, sha=self.sha, onPermanent=self.onPermanent
        let kind = subscriptionKind ?? (consumable ? "consumable" : "nonConsumable")
        let nativeKind: Product.ProductType = kind == "autoRenewing" ? .autoRenewable : kind == "nonRenewing" ? .nonRenewable : consumable ? .consumable : .nonConsumable
        var offer=try sha(Data((subscriptionKind != nil ? "psdk-apple-sub-v1|\(kind)|\(selection)" : consumable ? "psdk-apple-units-v1|\(quantity)|\(selection)" : "psdk-apple-base-v1|\(selection)").utf8))
        if let chosen=selectedOffer {
            guard kind=="autoRenewing",chosen.quote.sku==sku,scope.accountToken != nil else {throw AppleOfferFault.unsupported}
            offer=try sha(Data(offer.utf8)+chosen.fingerprint)
        }
        let preparedAt=now()
        var ticket=try await work { s in
            try Self.checkScope(s,scope)
            guard try Self.mapped(s,scope,sku,definition,kind:kind) else { throw StorageFault.constraint }
            if kind=="nonRenewing" { guard let termDuration=termDuration,let duration=try termDuration(s,scope.config,sku),duration>0,duration<=9_007_199_254_740_991 else { throw StorageFault.constraint } }
            return try CheckoutJournal(s).prepare(context:scope.context,operation:operation,product:definition,config:scope.config,offer:offer,now:preparedAt,deadline:deadline)
        }
        // Idempotent replay of an already advanced operation never resubmits.
        if ticket.state != "prepared" {
            let previous=ticket
            let linked=try await work { s in
                try s.rows("SELECT transaction_id FROM observations WHERE id=? AND context_id=? AND source='checkoutResolution'",[previous.id,previous.context],limit:1).first?[0]
            }
            return ApplePurchaseReply(ticket:ticket,transaction:linked)
        }
        let product: Product
        do {
            product=try await engine.freshPermanentProduct(sku:sku,selection:selection,kind:nativeKind)
            guard authorized() else { throw StorageFault.constraint }
            let t=ticket, time=now()
            ticket=try await work { try CheckoutJournal($0).authorize(t,now:time,freshOffer:offer,hostEligible:true) }
            // Re-fetch immediately before crossing the durable submission boundary.
            let fresh=try await engine.freshPermanentProduct(sku:sku,selection:selection,kind:nativeKind)
            guard StoreKitEngine.describe(fresh)==StoreKitEngine.describe(product), authorized() else { throw AppleCatalogFault.staleOffer }
            var selectedOption:Product.PurchaseOption?
            if let chosen=selectedOffer {
                let binding=AppleOfferScope(context:scope.context,app:scope.appId,environment:scope.environment,
                    subject:scope.subject,configuration:scope.config,accountToken:scope.accountToken)
                selectedOption=try await AppleOffers.option(chosen,scope:binding,operation:operation,clock:now,authorized:authorized)
            }
            guard authorized() else {throw StorageFault.constraint}
            let a=ticket, boundary=now()
            ticket=try await work { try CheckoutJournal($0).markMayHaveSubmitted(a,now:boundary,hostEligible:true,freshOffer:offer) }
            let callTime=now()
            guard authorized(), callTime >= boundary, callTime < ticket.deadline else { throw StorageFault.constraint }
            var options=Set<Product.PurchaseOption>()
            if let token=scope.accountToken { options.insert(.appAccountToken(token)) }
            if let auth=selectedOffer?.authorization {
                guard callTime>=auth.issuedAt,callTime<auth.expiresAt else {throw AppleOfferFault.invalidAuthorization}
            }
            if let option=selectedOption {options.insert(option)}
            if consumable { options.insert(.quantity(quantity)) }
            let result=try await fresh.purchase(options:options)
            let current=ticket, observed=now()
            switch result {
            case .userCancelled:
                ticket=try await work { try CheckoutJournal($0).observe(current,now:observed,outcome:.storeCancelled) }
                return ApplePurchaseReply(ticket:ticket,transaction:nil)
            case .pending:
                ticket=try await work { try CheckoutJournal($0).observe(current,now:observed,outcome:.pending) }
                return ApplePurchaseReply(ticket:ticket,transaction:nil)
            case .success(let verification):
                let c=try verified(verification,allowConsumable:consumable,allowSubscriptions:subscriptionKind != nil)
                guard case .verified(let returned)=verification, returned.productType==nativeKind, returned.purchasedQuantity==quantity, c.items.count==1, c.items[0].sku==sku, c.items[0].quantity==quantity, c.binding.products==[sku] else { throw EvidenceFault.mismatch }
                let response=try await work { s -> ApplePurchaseReply in
                    try Self.checkScope(s,scope)
                    let r=try TransactionReducer(db:s,evidence:evidence,sha256:sha).ingest(c,now:observed,onPermanent:{ try onPermanent?(c,$0) })
                    guard let tx=r.transactionId,try Self.proofMatches(s,evidence,c,tx) else { throw EvidenceFault.mismatch }
                    let resolved=try CheckoutJournal(s).observe(current,now:observed,outcome:.verifiedResolved,resolvedTransaction:tx,verifiedResolution:{ try Self.proofMatches(s,evidence,c,tx) })
                    return ApplePurchaseReply(ticket:resolved,transaction:tx,verification:verification)
                }
                return response
            @unknown default: throw EvidenceFault.unavailable
            }
        } catch {
            // A thrown purchase, failed proof write or lost authorization after boundary is uncertain.
            // If storage is unavailable, leave the durable boundary for recovery on next launch.
            let t=ticket, time=now(), outcome: CheckoutOutcome = ["prepared","presentationAuthorized"].contains(t.state) ? .localAbandon : .uncertain
            if let failed=try? await work({ try CheckoutJournal($0).observe(t,now:time,outcome:outcome) }) {
                return ApplePurchaseReply(ticket:failed,transaction:nil)
            }
            throw error
        }
    }
    /// Explicit sync only; normal launch recovery never prompts for account credentials.
    func synchronize(userAuthorized: Bool) async throws {
        guard userAuthorized else { throw StorageFault.constraint }
        try enter(); defer { busy=false }
        let scope=self.scope
        try await work { try Self.checkScope($0,scope) }
        guard authorized() else { throw StorageFault.constraint }
        try await AppStore.sync()
    }
    #if os(iOS)
    /// Presentation only. A successful return says nothing about code validity or ownership.
    /// Verified updates are recovered through the ordinary transaction pipeline.
    @available(iOS 16.0, *)
    func presentRedemption(scene: UIWindowScene,userAuthorized: Bool) async throws {
        guard userAuthorized else { throw StorageFault.constraint }
        try enter(); defer { busy=false }
        let scope=self.scope
        try await work { try Self.checkScope($0,scope) }
        guard authorized(),scene.activationState == .foregroundActive else { throw StorageFault.constraint }
        #if targetEnvironment(macCatalyst)
        throw EvidenceFault.unavailable
        #else
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { throw EvidenceFault.unavailable }
        try await AppStore.presentOfferCodeRedeemSheet(in:scene)
        #endif
    }
    #endif
    /// Out-of-band, verified non-consumable code redemption. No checkout correlation
    /// is inferred, and a replay is handled by the same durable transaction reducer.
    /// Subscription redemptions instead require the ordinary renewal-status pipeline.
    func observePermanentRedemption(_ result: VerificationResult<Transaction>) async throws -> IngestionResult {
        try enter(); defer { busy=false }
        guard case .verified(let t)=result,t.offerType == .code,scope.accountToken != nil else { throw EvidenceFault.mismatch }
        let c=try verified(result),scope=self.scope,evidence=self.evidence,sha=self.sha,time=now(),onPermanent=self.onPermanent
        return try await work { s in
            try Self.checkScope(s,scope)
            guard try Self.mapped(s,scope,t.productID),c.items.count==1,c.items[0].sku==t.productID,c.items[0].quantity==1 else { throw EvidenceFault.mismatch }
            return try TransactionReducer(db:s,evidence:evidence,sha256:sha).ingest(c,now:time,onPermanent:{ try onPermanent?(c,$0) })
        }
    }
    /// Store-managed acquisition/revocation. Never resolves a checkout. Delivery requires an explicit native policy.
    func observeExternalPermanent(_ result: VerificationResult<Transaction>) async throws -> IngestionResult {
        try enter(); defer { busy=false }
        return try await ingestExternalPermanent(result)
    }
    private func ingestExternalPermanent(_ result: VerificationResult<Transaction>) async throws -> IngestionResult {
        guard authorized() else { throw StorageFault.constraint }
        let c=try verified(result,external:true),scope=self.scope,evidence=self.evidence,sha=self.sha,time=now(),onPermanent=self.onPermanent
        return try await work { s in
            try Self.checkScope(s,scope)
            guard try Self.mapped(s,scope,c.binding.products[0]) else { throw EvidenceFault.mismatch }
            return try TransactionReducer(db:s,evidence:evidence,sha256:sha).ingest(c,now:time,onPermanent:{ try onPermanent?(c,$0) })
        }
    }
    /// Accepts both a purchase callback and a recovered unfinished item. A trusted
    /// host must establish non-delivery before an unknown intent becomes payable.
    func consumable(_ result:VerificationResult<Transaction>,
                    authorizeNew:@escaping (ConsumableIntent) throws -> Bool,
                    receipt:(units:Int64,digest:String)?=nil) async throws -> ConsumableIntent {
        try enter(); defer { busy=false }
        let c=try verified(result,allowConsumable:true,external:true)
        guard c.state=="purchased", c.verifiedKind=="consumable",
              (1...10).contains(c.items[0].quantity) else {throw EvidenceFault.mismatch}
        let scope=self.scope,evidence=self.evidence,sha=self.sha,time=now(),active=self.authorized
        return try await work { s in
            try Self.checkScope(s,scope)
            guard active(),try Self.mapped(s,scope,c.items[0].sku,kind:"consumable") else {throw EvidenceFault.mismatch}
            let row=try TransactionReducer(db:s,evidence:evidence,sha256:sha).ingest(c,now:time)
            guard let tx=row.transactionId,try Self.proofMatches(s,evidence,c,tx),
                  let id=try s.rows("SELECT d.id FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id WHERE d.context_id=? AND i.transaction_id=? AND d.benefit_key='consumableUnits'",[scope.context,tx],limit:1).first?[0] else {throw EvidenceFault.mismatch}
            let binding=ConsumableScope(context:scope.context,subject:scope.subject,config:scope.config)
            let delivery=ConsumableDelivery(s,scope:binding) { i,_,_ in
                guard active(),i.transaction==tx,i.quantity==Int64(c.items[0].quantity) else {return false}
                return try Self.proofMatches(s,evidence,c,tx)
            }
            let intent=try delivery.authorize(id:id,now:time,authorizeNew:authorizeNew)
            guard let receipt=receipt else {return intent}
            if receipt.units<intent.quantity {
                return try delivery.confirmProgress(id:id,key:intent.key,units:receipt.units,digest:receipt.digest,now:time)
            }
            return try delivery.confirmDelivery(id:id,key:intent.key,quantity:receipt.units,confirmationDigest:receipt.digest,now:time)
        }
    }

    /// Explicit read only. StoreKit may omit finished consumables; no complete-history claim,
    /// no receipt exposure, no ledger write, sync, delivery, checkout resolution or finish.
    func visibleHistory() async throws -> AppleVisibleHistory {
        try enter(); defer { busy=false }
        let scope=self.scope
        try await work { try Self.checkScope($0,scope) }
        var entries=[AppleVisibleHistoryEntry](), seen=Set<String>(), examined=0, truncated=false
        for await result in Transaction.all {
            guard authorized() else { throw StorageFault.constraint }
            if examined==128 { truncated=true; break }; examined+=1
            let c: VerifiedStoreObservation
            do { c=try verified(result,allowConsumable:true,allowSubscriptions:true,external:true) }
            catch is EvidenceFault { continue }
            let mapped=try await work { s in
                try Self.checkScope(s,scope)
                return try Self.mapped(s,scope,c.items[0].sku,kind:c.verifiedKind)
            }
            if mapped, seen.insert(c.binding.identityDigest).inserted {
                entries.append(AppleVisibleHistoryEntry(identityDigest:c.binding.identityDigest,kind:c.verifiedKind,sku:c.items[0].sku,ownership:c.ownership,state:c.state,quantity:c.items[0].quantity,purchasedAt:c.purchasedAt))
            }
        }
        try await work { try Self.checkScope($0,scope) }
        guard authorized() else { throw StorageFault.constraint }
        return AppleVisibleHistory(entries:entries,truncated:truncated)
    }
    /// Reconcile verified unfinished/current transactions and early updates. No negative inference,
    /// no auto-finish, no arbitrary association of a pending attempt with a historical purchase.
    func recover() async throws -> AppleRecoveryReport {
        try enter(); defer { busy=false }
        let scope=self.scope
        try await work { try Self.checkScope($0,scope) }
        var count=0, rejected=0, truncated=false
        func accept(_ result: VerificationResult<Transaction>) async throws {
            guard authorized() else { throw StorageFault.constraint }
            do {
                let result=try await ingestExternalPermanent(result)
                if result.disposition == "stale" { rejected+=1 } else { count+=1 }
            } catch is EvidenceFault { rejected+=1 }
        }
        var seen=0
        for await result in Transaction.unfinished { if seen==128 { truncated=true; break }; seen+=1; try await accept(result) }
        seen=0
        for await result in Transaction.currentEntitlements { if seen==128 { truncated=true; break }; seen+=1; try await accept(result) }
        for result in engine.verifiedUpdates() { try await accept(result) }
        return AppleRecoveryReport(ingested:count,rejected:rejected,truncated:truncated)
    }
    /// Only a newly purchased, still-unfinished item seen as currently owned
    /// can close a matching Ask to Buy attempt. Historical restore alone cannot.
    func resolveApproval(_ result:VerificationResult<Transaction>,transaction:String) async throws {
        try enter(); defer { busy=false }
        let c=try verified(result,external:true), scope=self.scope, evidence=self.evidence, time=now()
        guard c.state=="purchased",c.ownership=="purchased" else { return }
        try await work { s in
            try Self.checkScope(s,scope)
            let rows=try s.rows("""
                SELECT a.id FROM checkout_attempts a JOIN transactions t ON t.context_id=a.context_id
                JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id
                JOIN store_products p ON p.id=i.store_product_id AND p.context_id=i.context_id
                WHERE a.context_id=? AND a.state='pending' AND a.config_id=p.config_id AND a.product_id=p.definition_id
                AND t.id=? AND t.purchased_at>=a.created_at AND t.purchased_at<=?
                AND NOT EXISTS (SELECT 1 FROM observations WHERE transaction_id=t.id AND source='checkoutResolution')
                """,[scope.context,transaction,String(time)],limit:2)
            guard rows.count==1,let id=rows[0][0] else { return }
            let journal=CheckoutJournal(s)
            let ticket=try journal.current(context:scope.context,id:id)
            _=try journal.observe(ticket,now:time,outcome:.verifiedResolved,resolvedTransaction:transaction,
                verifiedResolution:{try Self.proofMatches(s,evidence,c,transaction)})
        }
    }
    /// Only finish a fresh, verified native result whose exact protected proof and delivery
    /// already satisfy the scheduler. No automatic retry after an uncertain dispatch.
    func finish(_ result: VerificationResult<Transaction>, transaction: String, owner: String, policy: SettlementPolicy, subscriptionProof: ((SQLiteStorage, String) throws -> Bool)? = nil) async throws -> Bool {
        try enter(); defer { busy=false }
        guard case .verified(let native)=result else { throw EvidenceFault.mismatch }
        let c=try verified(result,allowConsumable:true,allowSubscriptions:subscriptionProof != nil), scope=self.scope, evidence=self.evidence
        let revalidate: (SQLiteStorage,SettlementOrigin) throws -> Bool = { s,o in
            try Self.checkScope(s,scope)
            guard o.transaction==transaction,o.context==scope.context,o.provider=="apple",o.action=="finish" else { return false }
            if ["autoRenewing","nonRenewing"].contains(c.verifiedKind) {
                guard !native.isUpgraded, let verify=subscriptionProof, try verify(s,transaction) else { return false }
            }
            return try Self.proofMatches(s,evidence,c,transaction)
        }
        let time=now()
        let lease=try await work { s -> CompletionLease? in
            let scheduler=CompletionScheduler(s,revalidate:{ try revalidate(s,$0) })
            let id=try scheduler.request(context:scope.context,transaction:transaction,action:"finish",now:time,deadline:nil)
            return try scheduler.claim(context:scope.context,id:id,owner:owner,now:time,policy:policy)
        }
        guard let lease=lease else { return false }
        guard authorized() else { return false } // reservation expires into uncertain state
        let dispatchTime=now()
        guard dispatchTime>=time, dispatchTime<lease.until else { return false }
        try await work { s in try CompletionScheduler(s,revalidate:{try revalidate(s,$0)}).validateForDispatch(lease,now:dispatchTime) }
        // Storage execution may have taken longer than the lease. Never dispatch after
        // the persisted deadline, or after a clock rollback.
        let callTime=now()
        guard authorized(), callTime>=dispatchTime, callTime<lease.until else { return false }
        await native.finish()
        let completedAt=now()
        try await work { s in try CompletionScheduler(s,revalidate:{try revalidate(s,$0)}).finish(lease,now:completedAt,outcome:.confirmed,policy:policy) }
        return true
    }
    #if os(iOS) && canImport(CryptoKit) && canImport(Security)
    /// Production factory still requires a trusted native binding and explicit authorization.
    static func native(db: SQLiteStorage, evidence: ProtectedEvidence, scope: ApplePurchaseScope, authorized: @escaping () -> Bool, deliver: ((VerifiedStoreObservation,String) throws -> Void)? = nil, pipeline: LedgerPipeline? = nil, ledgerClock: @escaping () -> GrantTime = { GrantTime(now:0,trusted:false) }, familyRecipient: ((VerificationResult<Transaction>, ApplePurchaseScope) -> Bool)? = nil) -> ApplePermanentPurchases {
        ApplePermanentPurchases(db:db,evidence:evidence,scope:scope,claim:{ result,scope in
            guard case .verified(let tx)=result else { throw EvidenceFault.mismatch }
            let digest=try LedgerIdentity.digest(provider:"apple",appId:scope.appId,environment:scope.environment,storeId:String(tx.id))
            let binding=EvidenceBinding(contextId:scope.context,appId:scope.appId,provider:"apple",environment:scope.environment,subjectRef:scope.subject,identityDigest:digest,products:[tx.productID])
            return try VerifiedStoreObservation.apple(result,binding:binding,expectedAccountToken:scope.accountToken,familyRecipientAuthorized:tx.ownershipType == .familyShared && familyRecipient?(result,scope) == true)
        },sha:{ SHA256.hash(data:$0).map{String(format:"%02x",$0)}.joined() },now:{Int64(Date().timeIntervalSince1970*1000)},authorized:authorized,deliver:deliver,pipeline:pipeline,ledgerClock:ledgerClock,familyRecipient:familyRecipient)
    }
    #endif
}
#endif
