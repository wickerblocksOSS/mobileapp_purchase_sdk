#if canImport(StoreKit) && (os(iOS) || (os(Linux) && PSDK_CATALOG_HOST_TEST))
import Foundation
import StoreKit

/// Created only by the native host. The transient Flutter handle never becomes
/// the persistent account identity. A replacement immediately retires old work.
final class ApplePermanentBinding {
    let handle:String, pin:String, scope:ApplePurchaseScope
    let products:[String:String], benefits:[String:[String]]
    private let lock=NSLock()
    private var live=true
    func retire() { lock.lock(); live=false; lock.unlock() }
    func current() -> Bool { lock.lock(); defer { lock.unlock() }; return live }

    init(handle:String, pin:String, app:String, environment:String, token:UUID,
         products:[String:String], benefits:[String:[String]], sha:(Data)throws->String) throws {
        guard WireProtocol.id(handle) != nil, pin.hasPrefix("psdk-config-v1:"), EvidenceReference.isDigest(String(pin.dropFirst(15))),
              !app.isEmpty, ["production","test","xcode"].contains(environment),
              (1...128).contains(products.count), Set(products.values).count==products.count,
              Set(products.keys)==Set(benefits.keys),
              products.allSatisfy({ WireProtocol.id($0.key) != nil && WireProtocol.id($0.value) != nil }),
              benefits.values.allSatisfy({ keys in
                  (1...128).contains(keys.count) && Set(keys).count==keys.count &&
                  keys.allSatisfy { WireProtocol.id($0) != nil && $0 != "pendingPolicy" }
              }) else { throw StorageFault.constraint }
        self.handle=handle; self.pin=pin; self.products=products; self.benefits=benefits
        let subject=try sha(Data("psdk.apple.account.1|\(app)|\(environment)|\(token.uuidString)".utf8))
        scope=ApplePurchaseScope(context:subject,appId:app,environment:environment,subject:subject,
            config:try sha(Data("psdk.apple.config.1|\(subject)|\(pin)".utf8)),accountToken:token)
    }

    /// Insert the complete native allowlist atomically. Refuse config drift on reopen.
    func prepare(_ db:SQLiteStorage, now:Int64) throws -> [String:String] {
        guard current() else { throw StorageFault.constraint }
        let ctx=scope.context, cfg=scope.config
        if try db.rows("SELECT id FROM contexts WHERE id=?",[ctx],limit:1).isEmpty {
            try LedgerRepository(db).write { _ in
                try db.execute("INSERT INTO contexts(id,app_id,provider,environment,subject_ref,config_hash,epoch,created_at) VALUES(?,?,'apple',?,?,?,1,?)",
                    [ctx,scope.appId,scope.environment,scope.subject,String(pin.dropFirst(15)),String(now)])
                try db.execute("INSERT INTO config_revisions VALUES(?,?,?,'{}',?)",[cfg,ctx,String(pin.dropFirst(15)),String(now)])
                var ids=[String:String]()
                for key in Set(benefits.values.flatMap{$0}) {
                    let id=UUID().uuidString.lowercased()
                    ids[key]=id
                    try db.execute("INSERT INTO entitlement_definitions VALUES(?,?,?,'any',?)",[id,ctx,key,cfg])
                }
                for (key,sku) in products {
                    let id=UUID().uuidString.lowercased()
                    try db.execute("INSERT INTO product_definitions VALUES(?,?,?,'nonConsumable','sdkManaged',?)",[id,ctx,key,cfg])
                    try db.execute("INSERT INTO store_products(id,context_id,definition_id,config_id,sku,provider) VALUES(?,?,?,?,?,'apple')",
                        [UUID().uuidString.lowercased(),ctx,id,cfg,sku])
                    for benefit in benefits[key] ?? [] {
                        try db.execute("INSERT INTO product_entitlements VALUES(?,?,?,?,1,'{}')",[ctx,cfg,id,ids[benefit]])
                    }
                }
            }
        }
        try ApplePermanentPurchases.checkScope(db,scope)
        let rows=try db.rows("""
          SELECT p.logical_key,p.id,s.sku FROM product_definitions p JOIN store_products s
          ON s.definition_id=p.id AND s.config_id=p.config_id AND s.context_id=p.context_id
          WHERE p.context_id=? AND p.config_id=? AND p.delivery_policy='sdkManaged'
          AND p.kind='nonConsumable' AND s.provider='apple'
          """,[ctx,cfg],limit:128)
        guard rows.count==products.count else { throw StorageFault.constraint }
        var result=[String:String]()
        for row in rows {
            guard let key=row[0], let id=row[1], let sku=row[2], products[key]==sku,
                  let expected=benefits[key] else { throw StorageFault.constraint }
            let mapped=try db.rows("""
              SELECT e.entitlement_key FROM product_entitlements m JOIN entitlement_definitions e
              ON e.id=m.entitlement_definition_id AND e.context_id=m.context_id AND e.config_id=m.config_id
              WHERE m.context_id=? AND m.config_id=? AND m.product_definition_id=?
              """,[ctx,cfg,id],limit:128)
            guard Set(mapped.compactMap{$0[0]})==Set(expected) else { throw StorageFault.constraint }
            result[key]=id
        }
        return result
    }

    // Executed inline after the observation commit. The StoreKit-verified claim
    // is held only for this write, including the scheduler's proof check.
    func deliver(_ db:SQLiteStorage,_ evidence:ProtectedEvidence,_ claim:VerifiedStoreObservation,
                 _ tx:String,now:Int64) throws {
        guard current(), claim.binding.contextId==scope.context, claim.state=="purchased",
              claim.verifiedKind=="nonConsumable", claim.ownership=="purchased" else { throw EvidenceFault.mismatch }
        let history=ObservedHistoryScope(context:scope.context,app:scope.appId,provider:"apple",
            environment:scope.environment,subject:scope.subject,config:String(pin.dropFirst(15)),epoch:1)
        let policy=GrantPolicy(mode:.requireFresh,maxAgeMs:300_000,namedMappings:true,completeCoverage:false)
        let pipeline=try LedgerPipeline(db:db,scope:history,mode:"local",policy:policy) { [self] origin in
            guard current(), origin.transaction==tx, origin.sourceRevision==claim.sourceVersion else { return false }
            return try ApplePermanentPurchases.proofMatches(db,evidence,claim,tx)
        }
        try pipeline.advance(tx,time:GrantTime(now:now,trusted:true))
    }
}

@MainActor final class ApplePermanentRoute {
    let binding:ApplePermanentBinding, db:SQLiteStorage, coordinator:ApplePermanentPurchases
    let authorized:()->Bool, now:()->Int64
    init(binding:ApplePermanentBinding, db:SQLiteStorage, coordinator:ApplePermanentPurchases,
         authorized:@escaping ()->Bool, now:@escaping ()->Int64) {
        self.binding=binding; self.db=db; self.coordinator=coordinator
        self.authorized=authorized; self.now=now
    }
    private func work<T>(_ body:@escaping(SQLiteStorage)throws->T) async throws -> T {
        try await withCheckedThrowingContinuation { c in db.perform(body){c.resume(with:$0)} }
    }
    private func settle(_ result:VerificationResult<Transaction>,_ tx:String) async throws {
        guard authorized() else { throw StorageFault.constraint }
        let context=binding.scope.context
        let ready=try await work { db in
            try db.rows("SELECT id FROM completion_jobs WHERE context_id=? AND transaction_id=? AND action='finish' AND state IN ('ready','retryableFailure')",[context,tx],limit:1).count==1
        }
        if ready {
            _=try await coordinator.finish(result,transaction:tx,owner:UUID().uuidString,
                policy:SettlementPolicy(maxAttempts:3,leaseMs:30000,retryMs:10000))
        }
    }
    func execute(_ request:WireProtocol.Request) async throws -> [String:Any] {
        guard authorized(), binding.current(), binding.handle==request.contextId,
              request.payload["intent"] as? String=="applePermanentV1",
              let op=request.operationId,let session=request.sessionId,let epoch=request.epoch,
              request.payload["provider"] as? String=="apple",request.payload["mode"] as? String=="local"
              else { throw StorageFault.constraint }
        let b=binding, start=now()
        let ids=try await work { try b.prepare($0,now:start) }
        var output:[String:Any]=["method":request.method,"sessionId":session,"contextId":b.handle,"epoch":epoch,"operationId":op]
        switch request.method {
        case "purchase":
            guard let key=request.payload["productKey"] as? String, let definition=ids[key],
                  let sku=request.payload["sku"] as? String,b.products[key]==sku,
                  let selection=request.payload["selection"] as? String,
                  request.payload["kind"] as? String=="nonConsumable",WireProtocol.integer(request.payload["quantity"])==1
                  else { throw StorageFault.constraint }
            let reply=try await coordinator.purchase(operation:op,definition:definition,sku:sku,selection:selection,deadline:start+300_000)
            if let result=reply.verification,let tx=reply.transaction { try await settle(result,tx) }
            output["attemptId"]=reply.ticket.id
            output["state"]=["prepared","presentationAuthorized","mayHaveSubmitted"].contains(reply.ticket.state) ? "submissionUnknown":reply.ticket.state
            output["observedAtMs"]=now()
        case "restorePurchases","recoverPurchases":
            if request.method=="restorePurchases" { try await coordinator.synchronize(userAuthorized:true) }
            var rejected=0, truncated=false
            var candidates=[String:(VerificationResult<Transaction>,String)]()
            var observed=Set<String>()
            var unfinished=Set<String>()
            func ingest(_ result:VerificationResult<Transaction>, current:Bool, open:Bool=false) async throws {
                guard authorized(),b.current() else { throw StorageFault.constraint }
                guard case .verified(let native)=result,
                      let key=b.products.first(where:{$0.value==native.productID})?.key else { rejected+=1;return }
                do {
                    let event=try await coordinator.observeExternalPermanent(result)
                    guard let tx=event.transactionId,event.disposition != "stale" else { rejected+=1;return }
                    if candidates[tx]==nil || event.disposition != "duplicate" { candidates[tx]=(result,key) }
                    if open { unfinished.insert(tx) }
                    if current { observed.insert(tx) }
                } catch is EvidenceFault { rejected+=1 }
            }
            var count=0
            for await result in Transaction.unfinished {
                if count==128 { truncated=true;break }
                try await ingest(result,current:false,open:true); count+=1
            }
            count=0
            for await result in Transaction.currentEntitlements {
                if count==128 { truncated=true;break }
                try await ingest(result,current:true); count+=1
            }
            for result in StoreKitEngine.shared.verifiedUpdates() { try await ingest(result,current:false) }
            // A refund while the process was down can disappear from currentEntitlements.
            // Only explicit verified revocation is evidence, never an absent SKU.
            for sku in b.products.values {
                if let latest=await Transaction.latest(for:sku),case .verified(let t)=latest,
                   t.productID==sku,t.revocationDate != nil {
                    try await ingest(latest,current:false)
                }
            }
            var keys=Set<String>()
            for (tx,(result,key)) in candidates {
                let delivered=try await work { db in
                    try db.rows("""
                       SELECT t.id FROM transactions t JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id
                       WHERE t.context_id=? AND t.id=? AND t.purchase_state='purchased' AND t.verification_state='locallyVerified'
                       AND EXISTS (SELECT 1 FROM entitlement_grants g WHERE g.item_id=i.id AND g.status='active' AND g.revoked_at IS NULL)
                       AND NOT EXISTS (SELECT 1 FROM adjustment_observations WHERE item_id=i.id)
                       """,[b.scope.context,tx],limit:1).count==1
                }
                guard delivered else { continue }
                if unfinished.contains(tx) && observed.contains(tx) && !truncated {
                    try await coordinator.resolveApproval(result,transaction:tx)
                }
                if observed.contains(tx) { keys.insert(key) }
                try await settle(result,tx)
            }
            output["productKeys"]=keys.sorted(); output["rejected"]=rejected; output["truncated"]=truncated
        default: throw StorageFault.constraint
        }
        output["ledgerRevision"]=try await work { try LedgerRepository($0).currentRevision() }
        guard authorized(),b.current() else { throw StorageFault.constraint }
        return output
    }
}
#endif
