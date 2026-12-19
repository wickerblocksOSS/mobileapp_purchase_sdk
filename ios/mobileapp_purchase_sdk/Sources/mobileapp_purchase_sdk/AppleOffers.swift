#if canImport(StoreKit) && (os(iOS) || (os(Linux) && PSDK_CATALOG_HOST_TEST))
import Foundation
import StoreKit

/// Native-only discovery and exact, operation-bound subscription options.
@MainActor enum AppleOffers {
    private static func period(_ p: Product.SubscriptionPeriod) throws -> String {
        let unit: String
        switch p.unit { case .day:unit="D";case .week:unit="W";case .month:unit="M";case .year:unit="Y";@unknown default:throw AppleOfferFault.unsupported }
        return "P\(p.value)\(unit)"
    }
    static func discover(sku: String, scope: AppleOfferScope, authorized: ()->Bool, capture: (AppleOfferQuote,Product.SubscriptionOffer)->Void = {_,_ in}) async throws -> [AppleOfferQuote] {
        guard authorized(), [scope.context,scope.app,scope.environment,scope.subject,scope.configuration].allSatisfy({WireProtocol.id($0) != nil}), WireProtocol.id(sku) != nil,let before=await Storefront.current else { throw AppleOfferFault.unsupported }
        #if os(iOS)
        guard Bundle.main.bundleIdentifier==scope.app else {throw AppleOfferFault.unsupported}
        #endif
        let products=try await Product.products(for:[sku])
        guard products.count==1,let p=products.first,p.id==sku,p.type == .autoRenewable,let sub=p.subscription else {throw AppleOfferFault.unsupported}
        let base=StoreKitEngine.describe(p)
        guard base.valid else {throw AppleOfferFault.changed}
        var quotes=[AppleOfferQuote]()
        func add(_ offer: Product.SubscriptionOffer,_ kind: AppleOfferKind,_ eligibility: AppleOfferEligibility) throws {
            let mode: String
            switch offer.paymentMode {case .freeTrial:mode="freeTrial";case .payAsYouGo:mode="payAsYouGo";case .payUpFront:mode="payUpFront";default:throw AppleOfferFault.unsupported}
            let q=AppleOfferQuote(sku:sku,group:sub.subscriptionGroupID,storefront:before.id,currency:base.currency,kind:kind,offerId:offer.id,amount:NSDecimalNumber(decimal:offer.price).stringValue,displayPrice:offer.displayPrice,period:try period(offer.period),count:offer.periodCount,paymentMode:mode,baseAmount:base.amount,baseDisplayPrice:base.displayPrice,basePeriod:base.period ?? "",eligibility:eligibility)
            guard q.valid,quotes.count<128,!quotes.contains(where:{$0.kind==kind && $0.offerId==offer.id}) else {throw AppleOfferFault.changed}
            quotes.append(q);capture(q,offer)
        }
        if let intro=sub.introductoryOffer {try add(intro,.introductory,await sub.isEligibleForIntroOffer ? .eligible:.ineligible)}
        for offer in sub.promotionalOffers {try add(offer,.promotional,.unknown)}
        if #available(iOS 18.0, *) {
            // Only same-account, same-product, verified transaction+renewal results
            // can establish positive eligibility. Empty or partial coverage is unknown.
            let statuses=try? await sub.status
            var eligible=Set<String>(), covered=false, incomplete=false
            if let statuses=statuses,statuses.count<=128 {
                for s in statuses {
                    guard case .verified(let t)=s.transaction,case .verified(let r)=s.renewalInfo,
                          t.productID==sku,t.subscriptionGroupID==sub.subscriptionGroupID,t.ownershipType == .purchased,
                          scope.accountToken != nil,t.appAccountToken==scope.accountToken,t.originalID==r.originalTransactionID,
                          t.productID==r.currentProductID,t.environment==r.environment,
                          ((scope.environment=="test" && t.environment == .sandbox) || (scope.environment=="production" && t.environment == .production) || (scope.environment=="xcode" && t.environment == .xcode)),t.revocationDate==nil else {incomplete=true;continue}
                    covered=true;eligible.formUnion(r.eligibleWinBackOfferIDs)
                }
            }
            for offer in sub.winBackOffers {
                let state:AppleOfferEligibility = offer.id.map{eligible.contains($0)} == true && !incomplete ? .eligible : covered && !incomplete ? .ineligible : .unknown
                try add(offer,.winBack,state)
            }
        }
        guard authorized(),let after=await Storefront.current,after.id==before.id else {throw AppleOfferFault.changed}
        return quotes
    }
    static func option(_ requested:AppleOfferSelection,scope:AppleOfferScope,operation:String,
                       clock:()->Int64,authorized:()->Bool) async throws -> Product.PurchaseOption? {
        let quote=requested.quote
        var candidate:Product.SubscriptionOffer?
        let quotes=try await discover(sku:quote.sku,scope:scope,authorized:authorized) { q,offer in
            if q==quote {candidate=offer}
        }
        guard authorized(),let native=candidate,quotes.contains(quote) else {throw AppleOfferFault.changed}
        try AppleOfferPolicy.validate(quoted:quote,fresh:quote,scope:scope,operation:operation,
            now:clock(),authorization:requested.authorization,verify:requested.verify)
        switch quote.kind {
        case .introductory: return nil
        case .promotional:
            guard let auth=requested.authorization,let id=quote.offerId else {throw AppleOfferFault.requiresBackend}
            return .promotionalOffer(offerID:id,keyID:auth.keyId,nonce:auth.nonce,
                                     signature:auth.signature,timestamp:Int(auth.issuedAt))
        case .winBack:
            guard #available(iOS 18.0,*) else {throw AppleOfferFault.unsupported}
            return .winBackOffer(native)
        }
    }

    /// Requery rather than trusting previously displayed terms. No substitute offer.
    static func revalidate(_ quote:AppleOfferQuote,scope:AppleOfferScope,operation:String,now:Int64,authorization:ApplePromotionalAuthorization?=nil,verify:((ApplePromotionalAuthorization)->Bool)?=nil,authorized:()->Bool) async throws {
        let quotes=try await discover(sku:quote.sku,scope:scope,authorized:authorized)
        guard let fresh=quotes.filter({$0.kind==quote.kind && $0.offerId==quote.offerId}).single else {throw AppleOfferFault.changed}
        try AppleOfferPolicy.validate(quoted:quote,fresh:fresh,scope:scope,operation:operation,now:now,authorization:authorization,verify:verify)
    }
}
private extension Array { var single:Element? {count==1 ? first:nil} }
#endif
