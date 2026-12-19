package dev.storepurchases.android

/** Validation only, accessed under ProcessOwner's lock. No billing or ledger calls. */
internal class CommandScope private constructor(val header: Map<String, String>) {
    companion object {
        private val fields = mapOf(
            "purchase" to "productKey sku kind selection quantity",
            "queryOwnership" to "sku kind", "queryEntitlement" to "key",
            "queryHistory" to "source limit", "replayEvents" to "ledgerId revision limit",
            "pendingDeliveries" to "limit",
            "confirmDelivery" to "deliveryId idempotencyKey confirmationRef expectedRevision",
            "completePurchase" to "transactionRef action expectedRevision",
            "restorePurchases" to "", "refreshPurchases" to "", "reconcile" to "",
            "recoverPurchases" to "", "rebuildEntitlements" to "", "ledgerSnapshot" to "")
        val methods = fields.keys
        private val numbers = setOf("revision","limit","snapshotRevision","expectedRevision","quantity","configRevision")
        private fun normalize(raw: Map<String, Any?>): Map<String, String>? {
            val result = mutableMapOf<String, String>()
            for ((key,value) in raw) {
                result[key] = if (key in numbers) {
                    val n = WireProtocol.integer(value) ?: return null
                    if (n < 0) return null
                    n.toString()
                } else WireProtocol.id(value) ?: return null
            }
            return result
        }
        fun open(raw: Map<String, Any?>): CommandScope? {
            if (raw.keys != setOf("extension","provider","mode","configRevision","configHash") ||
                raw["extension"] != "commandsV1" || raw["provider"] != "google" ||
                raw["mode"] !in listOf("local","serverBacked","hybrid")) return null
            return CommandScope(normalize(raw - "configHash") ?: return null)
        }
    }

    var initialized = false
    private val attempts = mutableMapOf<String, Pair<String, Map<String,String>>>()

    fun validate(r: WireProtocol.Request): String {
        if (!initialized) return "notReady"
        val op = r.operationId ?: return "invalidRequest"
        val args = normalize(r.payload) ?: return "invalidRequest"
        if (!header.all { args[it.key] == it.value }) return "contextMismatch"
        val intent=args["intent"]
        if (intent!=null && (intent!="playPermanentV1" || header["mode"]!="local" ||
            r.method !in setOf("purchase","queryOwnership","refreshPurchases","restorePurchases","recoverPurchases"))) return "invalidRequest"
        val body = args - header.keys - "intent"
        val required = fields.getValue(r.method).split(' ').filter { it.isNotEmpty() }.toSet()
        val optional = when (r.method) {
            "queryHistory" -> setOf("cursor","snapshotRevision")
            "replayEvents" -> setOf("eventId")
            "purchase","queryOwnership" -> setOf("purchaseOptionId","basePlanId")
            else -> emptySet()
        }
        if (!body.keys.containsAll(required) || (body.keys - required - optional).isNotEmpty()) return "invalidRequest"
        val limit = body["limit"]?.toLong() ?: 0
        when (r.method) {
            "purchase","queryOwnership" -> {
                val kind = body["kind"]
                val plan = kind in listOf("autoRenewing","prepaid","installment")
                if (!plan && kind !in listOf("consumable","nonConsumable","rental")) return "unsupported"
                if ((plan && "purchaseOptionId" in body) || (!plan && "basePlanId" in body)) return "invalidRequest"
                if (r.method == "purchase" && (kind != "nonConsumable" || body["quantity"] != "1" ||
                    "purchaseOptionId" !in body)) return "invalidRequest"
            }
            "queryHistory" -> {
                if (limit !in 1L..500L || ("cursor" in body && "snapshotRevision" !in body)) return "invalidRequest"
                if (body["source"] == "serverAuthoritative" && header["mode"] == "local") return "unsupported"
                if (body["source"] !in listOf("locallyObserved","serverAuthoritative")) return "unsupported"
            }
            "pendingDeliveries" -> if (limit !in 1L..100L) return "invalidRequest"
            "replayEvents" -> if (limit !in 1L..32L) return "invalidRequest"
            "completePurchase" -> if (body["action"] !in listOf("consume","acknowledge")) return "unsupported"
        }
        if (r.method in setOf("purchase","confirmDelivery","completePurchase")) {
            val attempt = r.method to body
            val old = attempts[op]
            if (old != null && old != attempt) return "operationConflict"
            if (old == null && attempts.size >= 128) return "operationConflict"
            attempts[op] = attempt
        }
        return "notReady"
    }
}
