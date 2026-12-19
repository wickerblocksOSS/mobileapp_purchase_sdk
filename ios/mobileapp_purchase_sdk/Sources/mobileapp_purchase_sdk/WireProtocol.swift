import Foundation
import CoreFoundation

/// Pure, bounded StandardMessageCodec v1 DTO validation. Never calls StoreKit.
enum WireProtocol {
    static let methods = "dev.storepurchases/v1/methods"
    static let events = "dev.storepurchases/v1/events"
    static let maxInteger: Int64 = 9_007_199_254_740_991
    static let reserved: Set<String> = ["manageSubscriptions", "redeemOfferCode", "purchase", "initialize", "restorePurchases", "queryProducts", "reconcile", "confirmDelivery", "pendingDeliveries", "completePurchase", "resume", "closeSession", "queryPreviewCapabilities", "queryStorefrontCountry", "queryOwnership", "queryEntitlement", "queryHistory", "ledgerSnapshot", "replayEvents", "refreshPurchases", "recoverPurchases", "rebuildEntitlements"]
    static func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(String(cString: n.objCType)),
              n.compare(NSNumber(value: -maxInteger)) != .orderedAscending,
              n.compare(NSNumber(value: maxInteger)) != .orderedDescending else { return nil }
        return n.int64Value
    }
    static func id(_ value: Any?) -> String? {
        guard let s = value as? String, (1...128).contains(s.utf8.count),
              let first = s.utf8.first, (65...90).contains(first) || (97...122).contains(first) || (48...57).contains(first),
              s.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58, 95].contains($0) }) else { return nil }
        return s
    }
    static func map(_ raw: Any?) -> [String: Any]? {
        var nodes = 0, units = 0
        func valid(_ v: Any, _ depth: Int) -> Bool {
            nodes += 1
            guard nodes <= 2048, depth <= 8 else { return false }
            if v is NSNull { return true }
            if let s = v as? String { units += s.utf16.count; return s.utf16.count <= 4096 && units <= 65536 }
            if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() || integer(n) != nil }
            if let a = v as? [Any] { return a.count <= 128 && a.allSatisfy { valid($0, depth + 1) } }
            if let m = v as? [String: Any] { return m.count <= 64 && m.allSatisfy { !$0.key.isEmpty && $0.key.utf16.count <= 128 && valid($0.key, depth + 1) && valid($0.value, depth + 1) } }
            return false
        }
        guard let m = raw as? [String: Any], valid(m, 0) else { return nil }
        return m
    }
    struct Request {
        let requestId: String, method: String
        let operationId: String?, contextId: String?, sessionId: String?, epoch: Int64?
        let payload: [String: Any]
        init?(_ raw: Any?) {
            guard let m = WireProtocol.map(raw), WireProtocol.integer(m["protocol"]) == 1,
                  let requestId = WireProtocol.id(m["requestId"]), let method = WireProtocol.id(m["method"]),
                  let payload = m["payload"] as? [String: Any] else { return nil }
            for key in ["operationId", "contextId", "sessionId"] {
                guard let v = m[key], v is NSNull || WireProtocol.id(v) != nil else { return nil }
            }
            guard let e = m["epoch"], e is NSNull || (WireProtocol.integer(e).map { $0 >= 0 } ?? false) else { return nil }
            self.requestId = requestId; self.method = method; self.payload = payload
            operationId = WireProtocol.id(m["operationId"]); contextId = WireProtocol.id(m["contextId"])
            sessionId = WireProtocol.id(m["sessionId"]); epoch = WireProtocol.integer(e)
            if WireProtocol.reserved.contains(method) && (operationId == nil || contextId == nil || sessionId == nil || epoch == nil) { return nil }
            if ["openSession", "abandonSession"].contains(method) && (operationId == nil || contextId == nil || sessionId != nil || epoch != nil) { return nil }
            if method == "negotiate" {
                guard operationId == nil, contextId == nil, sessionId == nil, epoch == nil,
                      let min = WireProtocol.integer(payload["minMinor"]), let max = WireProtocol.integer(payload["maxMinor"]),
                      min >= 0, min <= max, max <= 65535 else { return nil }
            }
        }
    }
    static func reply(_ raw: Any?) -> [String: Any]? {
        guard let request = Request(raw) else { return nil }
        var response: [String: Any] = ["protocol": 1, "requestId": request.requestId, "revision": NSNull()]
        let error: String?
        switch request.method {
        case "negotiate":
            error = integer(request.payload["minMinor"]) == 0 ? nil : "unsupported"
            if error == nil { response["payload"] = ["major": 1, "minor": 0, "platform": "ios", "ready": false, "capabilities": (request.payload["extension"] as? String == "commandsV1" ? ["commandsV1"] : [String]())] }
        case "diagnostic": error = nil; response["payload"] = ["ready": false]
        default: error = reserved.contains(request.method) ? "notReady" : "unsupported"
        }
        if let code = error {
            response["status"] = "error"
            response["error"] = ["code": code, "retryable": false, "requiresUserAction": false]
        } else { response["status"] = "ok" }
        return response
    }
    static func event(_ raw: Any?) -> [String: Any]? {
        guard let m = map(raw), integer(m["protocol"]) == 1, let session = id(m["sessionId"]) else { return nil }
        return ["protocol": 1, "sessionId": session, "eventId": UUID().uuidString, "type": "transportReady",
                "timestampMs": Int64(Date().timeIntervalSince1970 * 1000), "revision": NSNull(), "contextId": NSNull(),
                "operationId": NSNull(), "epoch": NSNull(), "payload": ["ready": false]]
    }
}
