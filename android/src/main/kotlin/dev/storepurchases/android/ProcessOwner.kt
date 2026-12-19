package dev.storepurchases.android

import java.util.UUID

/** Process-local session registry; SQLiteStorage.shared owns the independent ledger. No billing connection or observer yet. */
internal class ProcessOwner {
    companion object { val shared = ProcessOwner() }
    data class Session(val id: String, val epoch: Long, val context: String, val client: String, val attachment: String)
    data class Work(val generation: Long, val kind: String)
    private val attachments = mutableSetOf<String>()
    private val sessions = mutableMapOf<String, Session>()
    private val closed = mutableMapOf<String, MutableMap<String, String>>()
    private val extensions = mutableSetOf<String>()
    private val commands = mutableMapOf<String, CommandScope>()
    private var fingerprint: String? = null
    private var epoch = 0L
    private var workGeneration = 0L
    private var work: Work? = null
    private val foreground = mutableSetOf<String>()
    @Synchronized fun attach(): String = UUID.randomUUID().toString().also { attachments.add(it) }
    @Synchronized fun detach(attachment: String) {
        attachments.remove(attachment); foreground.remove(attachment); closed.remove(attachment)
        extensions.remove(attachment)
        sessions.values.filter { it.attachment == attachment }.forEach { commands.remove(it.id) }
        sessions.values.removeAll { it.attachment == attachment }
        // Process owner and configuration survive engine detachment.
    }
    @Synchronized fun setForeground(attachment: String, available: Boolean) {
        if (available && attachment in attachments) foreground.add(attachment) else foreground.remove(attachment)
    }
    // A foreground attachment is necessary but never sufficient to launch checkout.
    @Synchronized fun hasPresentationContext(attachment: String, session: Session, mainThread: Boolean): Boolean =
        mainThread && attachment in foreground && isCurrent(attachment, session)
    // Only future native observer/storage work may use this coalescing primitive.
    @Synchronized fun beginWork(kind: String): Work? {
        if (work != null) return null
        return Work(++workGeneration, kind).also { work = it }
    }
    @Synchronized fun finishWork(ticket: Work): Boolean {
        if (work != ticket) return false
        work = null; return true
    }
    @Synchronized fun invalidateWork() { work = null; ++workGeneration }
    @Synchronized fun isCurrent(attachment: String, session: Session): Boolean =
        attachment in attachments && session.attachment == attachment && sessions[session.id] == session
    @Synchronized fun catalogSessionIsCurrent(attachment: String, negotiated: Boolean, r: WireProtocol.Request): Boolean {
        if (!negotiated || r.method !in setOf("queryProducts", "queryPlayCapabilities", "queryStorefrontCountry", "showBillingMessages")) return false
        val session = sessions[r.sessionId] ?: return false
        if(r.method=="showBillingMessages" && commands[session.id]?.initialized!=true) return false
        return isCurrent(attachment, session) && r.contextId == session.context && r.epoch == session.epoch && r.operationId != null
    }
    @Synchronized fun playPin(attachment:String,r:WireProtocol.Request):String? {
        val session=sessions[r.sessionId] ?: return null
        val scope=commands[session.id] ?: return null
        if (!scope.initialized || r.payload["intent"]!="playPermanentV1" || r.method !in CommandScope.methods ||
            !isCurrent(attachment,session) || r.contextId!=session.context || r.epoch!=session.epoch ||
            scope.validate(r)!="notReady") return null
        return fingerprint
    }
    private fun error(r: WireProtocol.Request, code: String) = mapOf("protocol" to 1, "requestId" to r.requestId, "revision" to null,
        "status" to "error", "error" to mapOf("code" to code, "retryable" to false, "requiresUserAction" to false))
    private fun ok(r: WireProtocol.Request, payload: Map<String, Any?>) = mapOf("protocol" to 1, "requestId" to r.requestId, "revision" to null, "status" to "ok", "payload" to payload)
    private fun snapshot(s: Session) = mapOf("sessionId" to s.id, "epoch" to s.epoch, "contextId" to s.context, "ready" to false, "readiness" to "blocked")
    @Synchronized fun dispatch(attachment: String, negotiated: Boolean, r: WireProtocol.Request,
        onRetired: (String) -> Unit = {}): Map<String, Any?>? {
        if (r.method == "negotiate" && attachment in attachments &&
            WireProtocol.integer(r.payload["minMinor"]) == 0L && r.payload["extension"] == "commandsV1") {
            extensions.add(attachment)
        }
        if (r.method !in WireProtocol.reserved && r.method !in setOf("openSession", "abandonSession", "resume", "closeSession")) return null
        if (attachment !in attachments) return error(r, "transportUnavailable")
        if (!negotiated) return error(r, "notReady")
        if (r.method == "abandonSession") {
            val context = r.contextId ?: return error(r, "invalidRequest")
            val client = r.operationId ?: return error(r, "invalidRequest")
            if (r.sessionId != null || r.epoch != null) return error(r, "invalidRequest")
            val retired = closed.getOrPut(attachment) { mutableMapOf() }
            val old = retired[client]
            if (old != null) return if (old == context) ok(r, mapOf("closed" to true)) else error(r, "contextMismatch")
            val existing = sessions.values.firstOrNull { it.attachment == attachment && it.client == client }
            if (existing != null && existing.context != context) return error(r, "contextMismatch")
            if (existing == null && retired.size + sessions.values.count { it.attachment == attachment } >= 1024) return error(r, "operationConflict")
            if (existing != null) { commands.remove(existing.id); sessions.remove(existing.id) }
            retired[client] = context
            if (existing != null) onRetired(existing.id)
            return ok(r, mapOf("closed" to true))
        }
        if (r.method == "openSession") {
            val scope = if (r.payload.keys == setOf("configHash")) null else {
                if (attachment !in extensions) return error(r, "unsupported")
                CommandScope.open(r.payload) ?: return error(r, "invalidRequest")
            }
            val hash = r.payload["configHash"] as? String
            val context = r.contextId; val client = r.operationId
            if (context == null || client == null || r.sessionId != null || r.epoch != null || hash == null || !hash.matches(Regex("psdk-config-v1:[0-9a-f]{64}"))) return error(r, "invalidRequest")
            if (fingerprint != null && fingerprint != hash) return error(r, "invalidConfiguration")
            val existing = sessions.values.firstOrNull { it.attachment == attachment && it.client == client }
            if (existing != null && commands[existing.id]?.header != scope?.header) return error(r, "operationConflict")
            if (existing != null) return if (existing.context == context) ok(r, snapshot(existing)) else error(r, "contextMismatch")
            val retired = closed[attachment].orEmpty()
            if (client in retired) return error(r, "contextMismatch")
            if (retired.size + sessions.values.count { it.attachment == attachment } >= 1024 || sessions.size >= 128 || epoch >= WireProtocol.MAX_INTEGER) return error(r, "operationConflict")
            fingerprint = hash
            val session = Session(UUID.randomUUID().toString(), ++epoch, context, client, attachment)
            if (scope != null) commands[session.id] = scope
            sessions[session.id] = session
            return ok(r, snapshot(session))
        }
        val session = sessions[r.sessionId] ?: return error(r, "contextMismatch")
        if (!isCurrent(attachment, session) || r.contextId != session.context || r.epoch != session.epoch || r.operationId == null) return error(r, "contextMismatch")
        val scope = commands[session.id]
        if (scope != null && r.method in CommandScope.methods) return error(r, scope.validate(r))
        return when (r.method) {
            "initialize" -> if (r.payload.keys == setOf("configHash") && r.payload["configHash"] == fingerprint) {
                scope?.initialized = true
                ok(r, snapshot(session))
            } else error(r, "invalidConfiguration")
            "resume" -> ok(r, snapshot(session))
            "queryPreviewCapabilities" -> if (r.payload.isEmpty()) ok(r, mapOf(
                "platform" to "android", "catalogApi" to true, "purchaseReady" to false,
                "accountBound" to false, "durableEvents" to false, "deliveryEnabled" to false)) else error(r, "invalidRequest")
            "closeSession" -> {
                commands.remove(session.id)
                sessions.remove(session.id)
                closed.getOrPut(attachment) { mutableMapOf() }[session.client] = session.context
                onRetired(session.id)
                ok(r, mapOf("closed" to true))
            }
            else -> error(r, "notReady")
        }
    }
}
