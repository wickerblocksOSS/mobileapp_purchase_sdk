import Foundation

// Read-only merchandise. Eligibility is not authorization and is not ownership.
enum AppleOfferEligibility: String { case eligible, ineligible, unknown }
enum AppleOfferKind: String { case introductory, promotional, winBack }
struct AppleOfferQuote: Equatable {
    let sku: String, group: String, storefront: String, currency: String
    let kind: AppleOfferKind, offerId: String?, amount: String, displayPrice: String
    let period: String, count: Int, paymentMode: String
    let baseAmount: String, baseDisplayPrice: String, basePeriod: String
    let eligibility: AppleOfferEligibility
    var valid: Bool {
        [sku,group,storefront].allSatisfy { WireProtocol.id($0) != nil } &&
        (kind == .introductory ? offerId == nil : offerId.flatMap { WireProtocol.id($0) } != nil) &&
        currency.range(of: "^[A-Z]{3}$",options:.regularExpression) != nil && currency != "XXX" &&
        amount.range(of: #"^(0|[1-9][0-9]{0,23})(\.[0-9]{1,18})?$"#,options:.regularExpression) != nil &&
        Decimal(string:baseAmount).map{$0>0} == true && !baseDisplayPrice.isEmpty && baseDisplayPrice.utf16.count <= 256 &&
        basePeriod.range(of:#"^P[1-9][0-9]{0,5}[DWMY]$"#,options:.regularExpression) != nil &&
        !displayPrice.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && displayPrice.utf16.count <= 256 &&
        period.range(of:#"^P[1-9][0-9]{0,5}[DWMY]$"#,options:.regularExpression) != nil && (1...10000).contains(count) &&
        ["freeTrial","payAsYouGo","payUpFront"].contains(paymentMode) &&
        (paymentMode == "freeTrial" ? Decimal(string:amount)==0 : Decimal(string:amount).map{$0>0} == true)
    }
}
struct AppleOfferScope: Equatable {
    let context: String, app: String, environment: String, subject: String, configuration: String
    let accountToken: UUID?
}
// An authenticated backend must attest the complete envelope, not merely the signature bytes.
// The StoreKit signature itself is opaque; it is never logged, stored in SQLite or sent to Dart.
struct ApplePromotionalAuthorization {
    let scope: AppleOfferScope, quote: AppleOfferQuote, operation: String
    let keyId: String, nonce: UUID, signature: Data, issuedAt: Int64, expiresAt: Int64
}
enum AppleOfferFault: Error { case unsupported, ineligible, unknownEligibility, changed, requiresBackend, invalidAuthorization }
enum AppleOfferPolicy {
    static func validate(quoted: AppleOfferQuote, fresh: AppleOfferQuote, scope: AppleOfferScope,
                         operation: String, now: Int64, authorization: ApplePromotionalAuthorization? = nil,
                         verify: ((ApplePromotionalAuthorization)->Bool)? = nil) throws {
        guard quoted.valid, fresh.valid, quoted == fresh else { throw AppleOfferFault.changed }
        if quoted.eligibility == .ineligible { throw AppleOfferFault.ineligible }
        if quoted.kind != .promotional {
            guard quoted.eligibility == .eligible else { throw AppleOfferFault.unknownEligibility }
            return
        }
        guard let a=authorization,let verify=verify else { throw AppleOfferFault.requiresBackend }
        guard a.scope==scope,scope.accountToken != nil,a.quote==quoted,a.operation==operation,
              WireProtocol.id(operation) != nil,WireProtocol.id(a.keyId) != nil,
              (1...4096).contains(a.signature.count),a.issuedAt>=0,now>=a.issuedAt,now<a.expiresAt,
              a.expiresAt<=9_007_199_254_740_991,a.expiresAt-a.issuedAt<=300_000,verify(a) else { throw AppleOfferFault.invalidAuthorization }

    }
}

struct AppleOfferSelection {
    let quote:AppleOfferQuote
    let authorization:ApplePromotionalAuthorization?
    let verify:((ApplePromotionalAuthorization)->Bool)?
    var fingerprint:Data {
        let q=quote
        let fields=[q.sku,q.group,q.storefront,q.currency,q.kind.rawValue,q.offerId ?? "",q.amount,
                    q.displayPrice,q.period,String(q.count),q.paymentMode,q.baseAmount,q.baseDisplayPrice,
                    q.basePeriod,q.eligibility.rawValue]
        return Data(fields.map {String($0.utf8.count)+":"+$0}.joined().utf8)
    }
}
