import Foundation

/// Validation only. The process owner serializes access and retires this state.
final class CommandScope {
    private static let fields = [
        "purchase": "productKey sku kind selection quantity",
        "queryOwnership": "sku kind", "queryEntitlement": "key",
        "queryHistory": "source limit", "replayEvents": "ledgerId revision limit",
        "pendingDeliveries": "limit",
        "confirmDelivery": "deliveryId idempotencyKey confirmationRef expectedRevision",
        "completePurchase": "transactionRef action expectedRevision",
        "restorePurchases": "", "refreshPurchases": "", "reconcile": "",
        "recoverPurchases": "", "rebuildEntitlements": "", "ledgerSnapshot": ""]
    static let methods = Set(fields.keys)
    private static let numbers: Set<String> = ["revision","limit","snapshotRevision","expectedRevision","quantity","configRevision"]
    private static func normalize(_ raw: [String: Any]) -> [String: String]? {
        var result = [String: String]()
        for (key,value) in raw {
            if numbers.contains(key) {
                guard let n = WireProtocol.integer(value), n >= 0 else { return nil }
                result[key] = String(n)
            } else {
                guard let id = WireProtocol.id(value) else { return nil }
                result[key] = id
            }
        }
        return result
    }
    let header: [String: String]
    var initialized = false
    private var attempts = [String: [String: String]]()

    init?(_ raw: [String: Any]) {
        guard Set(raw.keys) == ["extension","provider","mode","configRevision","configHash"],
              raw["extension"] as? String == "commandsV1", raw["provider"] as? String == "apple",
              let mode = raw["mode"] as? String, ["local","serverBacked","hybrid"].contains(mode),
              let values = Self.normalize(raw.filter { $0.key != "configHash" }) else { return nil }
        header = values
    }
    func validate(_ r: WireProtocol.Request) -> String {
        guard initialized else { return "notReady" }
        guard let op = r.operationId, var body = Self.normalize(r.payload),
              let fields = Self.fields[r.method] else { return "invalidRequest" }
        for (key,value) in header {
            guard body.removeValue(forKey: key) == value else { return "contextMismatch" }
        }
        if let intent=body.removeValue(forKey:"intent") {
            guard intent=="applePermanentV1",header["mode"]=="local",
                  ["purchase","restorePurchases","recoverPurchases"].contains(r.method) else { return "invalidRequest" }
        }
        let required = Set(fields.split(separator: " ").map(String.init))
        var optional = Set<String>()
        if r.method == "queryHistory" { optional = ["cursor","snapshotRevision"] }
        if r.method == "replayEvents" { optional = ["eventId"] }
        guard required.isSubset(of: body.keys), Set(body.keys).isSubset(of: required.union(optional)) else { return "invalidRequest" }
        let limit = Int64(body["limit"] ?? "") ?? 0
        switch r.method {
        case "purchase":
            guard body["kind"] == "nonConsumable", body["quantity"] == "1" else { return "invalidRequest" }
        case "queryOwnership":
            guard ["consumable","nonConsumable","autoRenewing","nonRenewing"].contains(body["kind"] ?? "") else { return "unsupported" }
        case "queryHistory":
            guard (1...500).contains(limit), body["cursor"] == nil || body["snapshotRevision"] != nil else { return "invalidRequest" }
            if body["source"] == "serverAuthoritative" && header["mode"] == "local" { return "unsupported" }
            guard ["locallyObserved","storeVisible","serverAuthoritative"].contains(body["source"] ?? "") else { return "unsupported" }
        case "pendingDeliveries": guard (1...100).contains(limit) else { return "invalidRequest" }
        case "replayEvents": guard (1...32).contains(limit) else { return "invalidRequest" }
        case "completePurchase": guard body["action"] == "finish" else { return "unsupported" }
        default: break
        }
        if ["purchase","confirmDelivery","completePurchase"].contains(r.method) {
            body["method"] = r.method
            if let old = attempts[op] {
                guard old == body else { return "operationConflict" }
            } else {
                guard attempts.count < 128 else { return "operationConflict" }
                attempts[op] = body
            }
        }
        return "notReady"
    }
}
