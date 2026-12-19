#if canImport(StoreKit) && (os(iOS) || (os(Linux) && PSDK_CATALOG_HOST_TEST))
import Foundation
import StoreKit

/// StoreKit 2 only. Process lifetime is independent of Flutter attachments.
final class StoreKitEngine {
    static let shared = StoreKitEngine()
    private let inbox = AppleObservationInbox<VerificationResult<Transaction>>()
    let catalog = AppleCatalog(fetch: StoreKitEngine.fetch)
    private init() {}
    static func storefrontCountry() async throws -> String {
        guard let country = await Storefront.current?.countryCode,
              country.utf8.count == 3, country.utf8.allSatisfy({ (65...90).contains($0) }) else { throw AppleCatalogFault.unavailable }
        return country
    }
    func startObserving() {
        guard inbox.startOnce() else { return }
        // The task is process-owned, not retained by a Flutter plugin or stream listener.
        Task { [inbox] in
            for await result in Transaction.updates {
                guard case .verified(let transaction) = result,
                      !transaction.productID.isEmpty, !result.jwsRepresentation.isEmpty,
                      result.jwsRepresentation.utf8.count <= ProtectedEvidence.maxProof else { continue }
                inbox.appendVerified(result)
            }
        }
    }
    // No account binding from Dart, no finishing, and no entitlement effects here.
    func verifiedUpdates() -> [VerificationResult<Transaction>] { inbox.snapshot() }
    /// Call only with a binding resolved by the trusted native context registry.
    /// Production ingestion remains gated; no proof from an untrusted Dart map.
    #if os(iOS) && canImport(CryptoKit)
    func verifiedObservation(_ result: VerificationResult<Transaction>, binding: EvidenceBinding, accountToken: UUID?) throws -> VerifiedStoreObservation {
        try VerifiedStoreObservation.apple(result, binding: binding, expectedAccountToken: accountToken)
    }
    #endif
    @MainActor func freshPermanentProduct(sku: String, selection: String, kind: Product.ProductType = .nonConsumable) async throws -> Product {
        guard let before=await Storefront.current else { throw AppleCatalogFault.unavailable }
        let products=try await Product.products(for:[sku])
        guard let after=await Storefront.current,before.id==after.id,products.count==1,
              let product=products.first,product.id==sku,product.type == kind else { throw AppleCatalogFault.staleOffer }
        try await catalog.validateFetchedSelection(selection,sku:sku,batch:AppleCatalogBatch(storefront:after.id,products:[Self.describe(product)]),kind:Self.describe(product).kind)
        return product
    }
    private static func fetch(_ ids: [String]) async throws -> AppleCatalogBatch {
        guard let before = await Storefront.current else { throw AppleCatalogFault.unavailable }
        let products = try await Product.products(for: ids)
        guard let after = await Storefront.current, before.id == after.id else { throw AppleCatalogFault.staleOffer }
        return AppleCatalogBatch(storefront: after.id, products: products.map(describe))
    }
    static func describe(_ product: Product) -> AppleCatalogProduct {
            let kind: String
            switch product.type {
            case .consumable: kind = "consumable"
            case .nonConsumable: kind = "nonConsumable"
            case .autoRenewable: kind = "autoRenewing"
            case .nonRenewable: kind = "nonRenewing"
            default: kind = "unknown"
            }
            let period: String? = product.subscription.flatMap { subscription in
                let p = subscription.subscriptionPeriod
                let unit: String
                switch p.unit {
                case .day: unit = "D"
                case .week: unit = "W"
                case .month: unit = "M"
                case .year: unit = "Y"
                @unknown default: return nil
                }
                return p.value > 0 ? "P\(p.value)\(unit)" : nil
            }
            return AppleCatalogProduct(sku: product.id, kind: kind, title: product.displayName, detail: product.description,
                amount: NSDecimalNumber(decimal: product.price).stringValue, currency: product.priceFormatStyle.locale.identifier == "xx_XX" ? "XXX" : product.priceFormatStyle.currencyCode,
                displayPrice: product.displayPrice, period: period, group: product.subscription?.subscriptionGroupID, familyShareable: product.isFamilyShareable)
    }
}
#endif
