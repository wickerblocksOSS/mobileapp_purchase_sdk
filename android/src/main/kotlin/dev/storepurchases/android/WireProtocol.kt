package dev.storepurchases.android

import java.util.UUID

/** Bounded StandardMessageCodec v1 DTOs; no store operation. */
internal object WireProtocol {
    const val METHODS = "dev.storepurchases/v1/methods"
    const val EVENTS = "dev.storepurchases/v1/events"
    const val MAX_INTEGER = 9_007_199_254_740_991L
    val reserved = setOf("showBillingMessages", "purchase", "initialize", "restorePurchases", "queryProducts", "queryPlayCapabilities", "reconcile", "confirmDelivery", "pendingDeliveries", "completePurchase", "resume", "closeSession", "queryPreviewCapabilities", "queryStorefrontCountry", "queryOwnership", "queryEntitlement", "queryHistory", "ledgerSnapshot", "replayEvents", "refreshPurchases", "recoverPurchases", "rebuildEntitlements")
    fun integer(v: Any?): Long? = when (v) {
        is Int -> v.toLong()
        is Long -> v.takeIf { it in -MAX_INTEGER..MAX_INTEGER }
        else -> null
    }
    fun id(v: Any?): String? = (v as? String)?.takeIf { it.length in 1..128 && (it.first() in 'a'..'z' || it.first() in 'A'..'Z' || it.first() in '0'..'9') && it.all { c -> c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c in "_.:-" } }
    fun map(raw: Any?): Map<String, Any?>? {
        var nodes = 0
        var units = 0
        fun valid(v: Any?, depth: Int): Boolean {
            if (++nodes > 2048 || depth > 8) return false
            return when (v) {
                null, is Boolean -> true
                is String -> { units += v.length; v.length <= 4096 && units <= 65536 }
                is Int, is Long -> integer(v) != null
                is List<*> -> v.size <= 128 && v.all { valid(it, depth + 1) }
                is Map<*, *> -> v.size <= 64 && v.all { (k, x) -> k is String && k.length in 1..128 && valid(k, depth + 1) && valid(x, depth + 1) }
                else -> false
            }
        }
        if (raw !is Map<*, *> || !valid(raw, 0)) return null
        @Suppress("UNCHECKED_CAST")
        return raw as Map<String, Any?>
    }
    data class Request(val requestId: String, val method: String, val operationId: String?,
                       val contextId: String?, val sessionId: String?, val epoch: Long?, val payload: Map<String, Any?>) {
        companion object {
            fun parse(raw: Any?): Request? {
                val m = map(raw) ?: return null
                if (integer(m["protocol"]) != 1L) return null
                val requestId = id(m["requestId"]) ?: return null
                val method = id(m["method"]) ?: return null
                val payload = map(m["payload"]) ?: return null
                for (k in listOf("operationId", "contextId", "sessionId")) {
                    if (!m.containsKey(k) || (m[k] != null && id(m[k]) == null)) return null
                }
                val epoch = integer(m["epoch"])
                if (!m.containsKey("epoch") || (m["epoch"] != null && (epoch == null || epoch < 0))) return null
                val op = id(m["operationId"]); val context = id(m["contextId"]); val session = id(m["sessionId"])
                if (method in reserved && (op == null || context == null || session == null || epoch == null)) return null
                if (method in setOf("openSession", "abandonSession") && (op == null || context == null || session != null || epoch != null)) return null
                if (method == "negotiate") {
                    val min = integer(payload["minMinor"]) ?: return null
                    val max = integer(payload["maxMinor"]) ?: return null
                    if (op != null || context != null || session != null || epoch != null || min < 0 || min > max || max > 65535) return null
                }
                return Request(requestId, method, op, context, session, epoch, payload)
            }
        }
    }
    fun reply(raw: Any?): Map<String, Any?>? {
        val r = Request.parse(raw) ?: return null
        val response = mutableMapOf<String, Any?>("protocol" to 1, "requestId" to r.requestId, "revision" to null)
        val error = when (r.method) {
            "negotiate" -> if (integer(r.payload["minMinor"]) == 0L) {
                response["payload"] = mapOf("major" to 1, "minor" to 0, "platform" to "android", "ready" to false, "capabilities" to if (r.payload["extension"] == "commandsV1") listOf("commandsV1") else emptyList<String>())
                null
            } else "unsupported"
            "diagnostic" -> { response["payload"] = mapOf("ready" to false); null }
            else -> if (r.method in reserved) "notReady" else "unsupported"
        }
        if (error == null) response["status"] = "ok" else {
            response["status"] = "error"
            response["error"] = mapOf("code" to error, "retryable" to false, "requiresUserAction" to false)
        }
        return response
    }
    fun event(raw: Any?): Map<String, Any?>? {
        val m = map(raw) ?: return null
        if (integer(m["protocol"]) != 1L) return null
        val session = id(m["sessionId"]) ?: return null
        return mapOf("protocol" to 1, "sessionId" to session, "eventId" to UUID.randomUUID().toString(), "type" to "transportReady",
            "timestampMs" to System.currentTimeMillis(), "revision" to null, "contextId" to null,
            "operationId" to null, "epoch" to null, "payload" to mapOf("ready" to false))
    }
}
