import Foundation

/// Process-local session registry; SQLiteStorage.shared owns the independent ledger. No storefront observer yet.
final class ProcessOwner {
    static let shared = ProcessOwner()
    struct Session: Equatable { let id: String; let epoch: Int64; let context: String; let client: String; let attachment: String }
    struct Work: Equatable { let generation: Int64; let kind: String }
    private let lock = NSRecursiveLock()
    private var attachments = Set<String>()
    private var sessions = [String: Session]()
    private var closed = [String: [String: String]]()
    private var extensions = Set<String>()
    private var commands = [String: CommandScope]()
    private var fingerprint: String?
    private var epoch: Int64 = 0
    private var workGeneration: Int64 = 0
    private var work: Work?
    private var foreground = Set<String>()
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    func attach() -> String { locked { let id = UUID().uuidString; attachments.insert(id); return id } }
    func detach(_ attachment: String) { locked {
        attachments.remove(attachment); foreground.remove(attachment); closed.removeValue(forKey: attachment)
        extensions.remove(attachment)
        for session in sessions.values where session.attachment == attachment { commands.removeValue(forKey: session.id) }
        sessions = sessions.filter { $0.value.attachment != attachment }
    } }
    func setForeground(_ attachment: String, _ available: Bool) { locked {
        if available && attachments.contains(attachment) { foreground.insert(attachment) } else { foreground.remove(attachment) }
    } }
    // A foreground attachment is necessary but never sufficient to launch checkout.
    func hasPresentationContext(_ attachment: String, _ session: Session, mainThread: Bool) -> Bool { locked {
        mainThread && foreground.contains(attachment) && isCurrent(attachment, session)
    } }
    func beginWork(_ kind: String) -> Work? { locked {
        guard work == nil else { return nil }; workGeneration += 1
        let ticket = Work(generation: workGeneration, kind: kind); work = ticket; return ticket
    } }
    func finishWork(_ ticket: Work) -> Bool { locked {
        guard work == ticket else { return false }; work = nil; return true
    } }
    func invalidateWork() { locked { work = nil; workGeneration += 1 } }
    func isCurrent(_ attachment: String, _ session: Session) -> Bool { locked {
        attachments.contains(attachment) && session.attachment == attachment && sessions[session.id] == session
    } }
    // Public storefront metadata only. This does not authenticate an account or authorize a purchase.
    func catalogSessionIsCurrent(_ attachment: String, negotiated: Bool, _ r: WireProtocol.Request) -> Bool { locked {
        guard negotiated, ["queryProducts", "queryStorefrontCountry", "manageSubscriptions", "redeemOfferCode"].contains(r.method), let id = r.sessionId, let session = sessions[id] else { return false }
        if ["manageSubscriptions","redeemOfferCode"].contains(r.method), commands[id]?.initialized != true { return false }
        return isCurrent(attachment, session) && r.contextId == session.context && r.epoch == session.epoch && r.operationId != nil
    } }
    // A validated, initialized local command still needs native authorization.
    func applePin(_ attachment:String, _ r:WireProtocol.Request) -> String? { locked {
        guard r.payload["intent"] as? String=="applePermanentV1",
              ["purchase","restorePurchases","recoverPurchases"].contains(r.method),
              let id=r.sessionId, let session=sessions[id], isCurrent(attachment,session),
              session.context==r.contextId, session.epoch==r.epoch,
              let scope=commands[id], scope.initialized, scope.header["mode"]=="local",
              scope.validate(r)=="notReady" else { return nil }
        return fingerprint
    } }
    private func error(_ r: WireProtocol.Request, _ code: String) -> [String: Any] {
        ["protocol": 1, "requestId": r.requestId, "revision": NSNull(), "status": "error", "error": ["code": code, "retryable": false, "requiresUserAction": false]]
    }
    private func ok(_ r: WireProtocol.Request, _ payload: [String: Any]) -> [String: Any] {
        ["protocol": 1, "requestId": r.requestId, "revision": NSNull(), "status": "ok", "payload": payload]
    }
    private func snapshot(_ s: Session) -> [String: Any] {
        ["sessionId": s.id, "epoch": s.epoch, "contextId": s.context, "ready": false, "readiness": "blocked"]
    }
    func dispatch(_ attachment: String, negotiated: Bool, _ r: WireProtocol.Request) -> [String: Any]? { locked {
        if r.method == "negotiate", attachments.contains(attachment),
           WireProtocol.integer(r.payload["minMinor"]) == 0, r.payload["extension"] as? String == "commandsV1" {
            extensions.insert(attachment)
        }
        guard WireProtocol.reserved.contains(r.method) || ["openSession", "abandonSession", "resume", "closeSession"].contains(r.method) else { return nil }
        guard attachments.contains(attachment) else { return error(r, "transportUnavailable") }
        guard negotiated else { return error(r, "notReady") }
        if r.method == "abandonSession" {
            guard let context = r.contextId, let client = r.operationId, r.sessionId == nil, r.epoch == nil else { return error(r, "invalidRequest") }
            if let old = closed[attachment]?[client] { return old == context ? ok(r, ["closed": true]) : error(r, "contextMismatch") }
            let existing = sessions.values.first { $0.attachment == attachment && $0.client == client }
            if let existing = existing, existing.context != context { return error(r, "contextMismatch") }
            if existing == nil, (closed[attachment]?.count ?? 0) + sessions.values.filter({ $0.attachment == attachment }).count >= 1024 { return error(r, "operationConflict") }
            if let existing = existing { commands.removeValue(forKey: existing.id); sessions.removeValue(forKey: existing.id) }
            closed[attachment, default: [:]][client] = context
            return ok(r, ["closed": true])
        }
        if r.method == "openSession" {
            var scope: CommandScope?
            if Set(r.payload.keys) != ["configHash"] {
                guard extensions.contains(attachment) else { return error(r, "unsupported") }
                guard let parsed = CommandScope(r.payload) else { return error(r, "invalidRequest") }
                scope = parsed
            }
            guard let hash = r.payload["configHash"] as? String, hash.utf8.count == 79,
                  hash.hasPrefix("psdk-config-v1:"), hash.dropFirst(15).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let context = r.contextId, let client = r.operationId, r.sessionId == nil, r.epoch == nil else { return error(r, "invalidRequest") }
            if let pinned = fingerprint, pinned != hash { return error(r, "invalidConfiguration") }
            if let existing = sessions.values.first(where: { $0.attachment == attachment && $0.client == client }) {
                guard commands[existing.id]?.header == scope?.header else { return error(r, "operationConflict") }
                return existing.context == context ? ok(r, snapshot(existing)) : error(r, "contextMismatch")
            }
            if closed[attachment]?[client] != nil { return error(r, "contextMismatch") }
            guard (closed[attachment]?.count ?? 0) + sessions.values.filter({ $0.attachment == attachment }).count < 1024,
                  sessions.count < 128, epoch < WireProtocol.maxInteger else { return error(r, "operationConflict") }
            fingerprint = hash; epoch += 1
            let session = Session(id: UUID().uuidString, epoch: epoch, context: context, client: client, attachment: attachment)
            commands[session.id] = scope
            sessions[session.id] = session; return ok(r, snapshot(session))
        }
        guard let id = r.sessionId, let session = sessions[id], isCurrent(attachment, session), r.contextId == session.context,
              r.epoch == session.epoch, r.operationId != nil else { return error(r, "contextMismatch") }
        if let scope = commands[id], CommandScope.methods.contains(r.method) {
            return error(r, scope.validate(r))
        }
        switch r.method {
        case "initialize":
            guard Set(r.payload.keys) == ["configHash"], (r.payload["configHash"] as? String) == fingerprint else { return error(r, "invalidConfiguration") }
            commands[id]?.initialized = true
            return ok(r, snapshot(session))
        case "resume": return ok(r, snapshot(session))
        case "queryPreviewCapabilities":
            guard r.payload.isEmpty else { return error(r, "invalidRequest") }
            return ok(r, ["platform": "ios", "catalogApi": true, "purchaseReady": false,
                          "accountBound": false, "durableEvents": false, "deliveryEnabled": false])
        case "closeSession":
            commands.removeValue(forKey: id)
            sessions.removeValue(forKey: id)
            closed[attachment, default: [:]][session.client] = session.context
                return ok(r, ["closed": true])
        default: return error(r, "notReady")
        }
    } }
}
