import Foundation

// Store-independent value boundary for the native StoreKit 2 adapter.
enum AppleCatalogFault: String, Error { case invalidRequest, unavailable, staleOffer, invalidProduct }
struct AppleCatalogRequest: Equatable {
    let sku: String, kind: String
    static let kinds: Set<String> = ["consumable", "nonConsumable", "autoRenewing", "nonRenewing"]
    init(sku: String, kind: String) throws {
        guard WireProtocol.id(sku) != nil, Self.kinds.contains(kind) else { throw AppleCatalogFault.invalidRequest }
        self.sku = sku; self.kind = kind
    }
    static func decode(_ payload: [String: Any], appId: String) throws -> [Self] {
        guard Set(payload.keys) == ["appId", "products"], payload["appId"] as? String == appId,
              let rows = payload["products"] as? [[String: Any]], (1...8).contains(rows.count) else { throw AppleCatalogFault.invalidRequest }
        let requests = try rows.map { row -> Self in
            guard Set(row.keys) == ["sku", "kind"], let sku = row["sku"] as? String, let kind = row["kind"] as? String else { throw AppleCatalogFault.invalidRequest }
            return try Self(sku: sku, kind: kind)
        }
        guard Set(requests.map { $0.sku }).count == requests.count else { throw AppleCatalogFault.invalidRequest }
        return requests
    }
}
struct AppleCatalogProduct: Equatable {
    let sku: String, kind: String, title: String, detail: String, amount: String, currency: String, displayPrice: String
    let period: String? // Base subscription period; no introductory/promotional offer is represented.
    let familyShareable: Bool? // Native product capability, never ownership.
    let group: String? // Native-only; included in selection equality.
    init(sku: String,kind: String,title: String,detail: String,amount: String,currency: String,displayPrice: String,period: String?,group: String? = nil, familyShareable: Bool? = nil) {
        self.sku=sku;self.kind=kind;self.title=title;self.detail=detail;self.amount=amount;self.currency=currency;self.displayPrice=displayPrice;self.period=period;self.group=group;self.familyShareable=familyShareable
    }
    var valid: Bool {
        WireProtocol.id(sku) != nil && AppleCatalogRequest.kinds.contains(kind) &&
        (1...512).contains(title.utf16.count) && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && detail.utf16.count <= 2048 && (1...256).contains(displayPrice.utf16.count) && !displayPrice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        amount.range(of: #"^(0|[1-9][0-9]{0,23})(\.[0-9]{1,18})?$"#, options: .regularExpression) != nil &&
        currency.utf8.count == 3 && currency.utf8.allSatisfy { (65...90).contains($0) } && currency != "XXX" &&
        (kind == "autoRenewing" ? (group.map { WireProtocol.id($0) != nil } ?? false) && period.map { WireProtocol.id($0) != nil && $0.range(of: #"^P[1-9][0-9]*[DWMY]$"#, options: .regularExpression) != nil } == true : period == nil)
    }
    func wire(ticket: String) -> [String: Any] {
        ["sku": sku, "kind": kind, "title": title, "description": detail, "price": ["amountDecimal": amount, "currency": currency, "displayPrice": displayPrice], "period": period as Any? ?? NSNull(), "selectionId": ticket, "familyShareable": familyShareable as Any? ?? NSNull()]
    }
}
struct AppleCatalogBatch {
    let storefront: String, products: [AppleCatalogProduct]
}
struct AppleCatalogSelection {
    let product: AppleCatalogProduct, storefront: String, deadline: UInt64
}

/// Actor-owned, short-lived opaque selections; no cached StoreKit Product objects.
/// Checkout must re-fetch the exact base offer and compare it before presentation.
actor AppleCatalog {
    typealias Fetch = ([String]) async throws -> AppleCatalogBatch
    private let fetch: Fetch, now: () -> UInt64
    private var selections: [String: AppleCatalogSelection] = [:]
    private let ttl: UInt64 = 60_000_000_000
    private var generation: UInt64 = 0
    init(fetch: @escaping Fetch, now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) { self.fetch = fetch; self.now = now }
    func refresh(_ requests: [AppleCatalogRequest]) async throws -> [String: Any] {
        guard (1...8).contains(requests.count), Set(requests.map { $0.sku }).count == requests.count else { throw AppleCatalogFault.invalidRequest }
        generation &+= 1; let current = generation
        selections.removeAll()
        let batch = try await fetch(requests.map { $0.sku })
        guard generation == current else { throw AppleCatalogFault.staleOffer }
        guard WireProtocol.id(batch.storefront) != nil else { throw AppleCatalogFault.unavailable }
        var found: [String: AppleCatalogProduct] = [:]
        let requested = Set(requests.map { $0.sku })
        for product in batch.products {
            guard requested.contains(product.sku), found.updateValue(product, forKey: product.sku) == nil else { throw AppleCatalogFault.invalidProduct }
        }
        let deadline = now().addingReportingOverflow(ttl)
        guard !deadline.overflow else { throw AppleCatalogFault.unavailable }
        var rows: [[String: Any]] = [], issues: [[String: String]] = []
        for request in requests {
            guard let product = found[request.sku] else { issues.append(["sku": request.sku, "reason": "missing"]); continue }
            guard product.kind == request.kind else { issues.append(["sku": request.sku, "reason": "typeMismatch"]); continue }
            guard product.valid else { issues.append(["sku": request.sku, "reason": "invalidMetadata"]); continue }
            let id = UUID().uuidString.lowercased()
            selections[id] = AppleCatalogSelection(product: product, storefront: batch.storefront, deadline: deadline.partialValue)
            rows.append(product.wire(ticket: id))
        }
        return ["storefront": batch.storefront, "products": rows, "issues": issues]
    }
    // Validate metadata from the exact native Product that will be submitted, not a second cached Product.
    func validateFetchedSelection(_ id: String, sku: String, batch: AppleCatalogBatch, kind: String = "nonConsumable") throws {
        guard let selection = selections[id], selection.product.sku == sku,
              selection.product.kind == kind, now() < selection.deadline,
              batch.storefront == selection.storefront, batch.products == [selection.product] else {
            throw AppleCatalogFault.staleOffer
        }
    }
    func validateSelection(_ id: String, sku: String, kind: String) async throws -> AppleCatalogProduct {
        guard let selection = selections[id], selection.product.sku == sku, selection.product.kind == kind,
              now() < selection.deadline else { throw AppleCatalogFault.staleOffer }
        let current = generation
        let batch = try await fetch([sku])
        guard generation == current, now() < selection.deadline, batch.storefront == selection.storefront,
              batch.products.count == 1, batch.products.first == selection.product else { throw AppleCatalogFault.staleOffer }
        return selection.product
    }
}

/// Bounded process-local observation inbox. No proof is published to Flutter.
/// A future trusted binding consumer must reconcile unfinished/current/history
/// and ingest through VerifiedStoreObservation.apple; this is not a durable queue.
final class AppleObservationInbox<Value> {
    private let lock = NSLock()
    private var entries: [Value] = []
    private let limit: Int
    private var started = false
    init(limit: Int = 64) { precondition(limit > 0); self.limit = limit }
    func startOnce() -> Bool { lock.lock(); defer { lock.unlock() }; if started { return false }; started = true; return true }
    func appendVerified(_ value: Value) { lock.lock(); defer { lock.unlock() }; if entries.count == limit { entries.removeFirst() }; entries.append(value) }
    func snapshot() -> [Value] { lock.lock(); defer { lock.unlock() }; return entries }
    // Always true in PSDK-15: no durable account binding or reconciliation exists yet.
    var requiresReconciliation: Bool { true }
}
