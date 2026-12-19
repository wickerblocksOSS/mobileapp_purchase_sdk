package dev.storepurchases.android

import java.security.KeyFactory
import java.security.interfaces.RSAPublicKey
import java.security.spec.X509EncodedKeySpec
import android.util.Base64
import java.util.UUID

/** Main-serialized port. The Android adapter marshals every callback to main. */
internal interface PlayClient {
    val ready: Boolean
    fun connect(setup: (Int) -> Unit, disconnected: () -> Unit)
    fun close()
    fun query(skus: List<String>, callback: (PlayQuery) -> Unit)
    fun querySubscriptions(skus: List<String>, callback: (PlayQuery)->Unit) { callback(PlayQuery(null)) }
    fun messages(activity:android.app.Activity,callback:(Boolean?)->Unit) { callback(null) }
    fun country(callback: (Int?, String?) -> Unit) { callback(null, null) }
    fun feature(feature: String): Int
}
internal interface PlayClock {
    fun now(): Long
    fun later(ms: Long, action: () -> Unit)
}
internal data class PlayReady(val code: Int?, val fault: String? = null) { val ok get() = code == 0 && fault == null }

/** Host-native key configuration; no private key, no Dart-supplied key, no silent replacement. */
internal class PlayVerificationKey {
    private var configured: RSAPublicKey? = null
    fun configure(encoded: String): Boolean {
        if (encoded.length !in 1..8192) return false
        val key = runCatching { KeyFactory.getInstance("RSA").generatePublic(X509EncodedKeySpec(Base64.decode(encoded, Base64.NO_WRAP))) as RSAPublicKey }.getOrNull() ?: return false
        if (key.modulus.bitLength() < 2048 || key.modulus.bitLength() > 8192) return false
        if (configured != null && !configured!!.encoded.contentEquals(key.encoded)) return false
        configured = key
        return true
    }
    fun requireKey(): RSAPublicKey = configured ?: throw IllegalStateException("Play verification key unavailable")
    val available get() = configured != null
}

/** Single application process owner; all calls and callbacks on one serialized dispatcher. */
internal class PlayBillingManager(private val factory: () -> PlayClient, private val clock: PlayClock) {
    private var client: PlayClient? = null
    private var generation = 0L
    private var connecting = false
    private val waiters = mutableListOf<(PlayReady) -> Unit>()
    private val queries = mutableMapOf<String, (PlayCatalogReply) -> Unit>()
    private data class Saved(val scope: String, val at: Long, val generation: Long, val selection: PlaySelection)
    private val selections = mutableMapOf<String, Saved>()
    private val purchaseInbox = java.util.ArrayDeque<PlayReceipt>()
    private var permanentResult:((PlayReceiptBatch)->Unit)?=null
    private var updatesEpoch = 0L
    private var inboxOverflow = false
    private var ownershipBusy = false
    private val launchFences = mutableMapOf<String,String>()
    private val refreshes = mutableMapOf<String, String>()
    val verificationKey = PlayVerificationKey()
    private fun flush(state: PlayReady) {
        val pending = waiters.toList(); waiters.clear()
        pending.forEach { it(state) }
    }
    private fun invalidate(state: PlayReady) {
        ++generation; connecting = false
        val old = client; client = null
        selections.clear(); refreshes.clear(); launchFences.clear()
        val pending = queries.values.toList(); queries.clear()
        runCatching { old?.close() }
        permanentResult?.invoke(PlayReceiptBatch(null))
        flush(state); pending.forEach { it(PlayCatalogReply(state.code, fault = state.fault ?: "disconnected")) }
    }
    fun ensureReady(callback: (PlayReady) -> Unit) {
        if (client?.ready == true && !connecting) { callback(PlayReady(0)); return }
        if (waiters.size >= 64) { callback(PlayReady(null, "busy")); return }
        if (connecting) { waiters.add(callback); return }
        if (client != null) invalidate(PlayReady(null, "disconnected"))
        waiters.add(callback); connecting = true
        val epoch = ++generation
        try {
            val candidate = factory(); client = candidate
            (candidate as? PlayPurchaseClient)?.observe { update ->
                if (generation == epoch) {
                    updatesEpoch++
                    permanentResult?.invoke(update)
                    if (update.code != 0 || update.receipts.size > 128) inboxOverflow = true
                    else for (receipt in update.receipts) {
                        if (purchaseInbox.size == 128) { purchaseInbox.removeFirst(); inboxOverflow = true }
                        purchaseInbox.addLast(receipt)
                    }
                }
            }
            clock.later(10000) { if (generation == epoch && connecting) invalidate(PlayReady(null, "timeout")) }
            candidate.connect({ code ->
                if (generation == epoch && connecting) {
                    if (code == 0 && candidate.ready) { connecting = false; flush(PlayReady(0)) }
                    else invalidate(PlayReady(code, "setupFailed"))
                }
            }, { if (generation == epoch) invalidate(PlayReady(null, "disconnected")) })
        } catch (_: Exception) { if (generation == epoch) invalidate(PlayReady(null, "clientUnavailable")) }
    }
    fun forget(scope: String) {
        launchFences.remove(scope); refreshes.remove(scope); selections.entries.removeAll { it.value.scope == scope }
    }
    fun query(scope: String, requests: List<PlayProductRequest>, callback: (PlayCatalogReply) -> Unit) {
        if (!connecting && client != null && client?.ready != true) invalidate(PlayReady(null, "disconnected"))
        forget(scope)
        if (requests.size !in 1..8 || requests.map{it.kind in playSubscriptionKinds}.distinct().size!=1 || requests.map { it.sku }.distinct().size != requests.size || refreshes.size >= 128) { callback(PlayCatalogReply(null, fault = "invalidRequest")); return }
        val requestId = UUID.randomUUID().toString(); refreshes[scope] = requestId
        fun done(result: PlayCatalogReply) {
            if (refreshes[scope] == requestId) refreshes.remove(scope)
            callback(result)
        }
        ensureReady { ready ->
            if (!ready.ok) { done(PlayCatalogReply(ready.code, fault = ready.fault)); return@ensureReady }
            val c = client
            if (refreshes[scope] != requestId || c == null) { done(PlayCatalogReply(null, fault = "superseded")); return@ensureReady }
            if (queries.size >= 64) { done(PlayCatalogReply(null, fault = "busy")); return@ensureReady }
            val epoch = generation
            queries[requestId] = ::done
            fun fail(fault: String) { queries.remove(requestId)?.invoke(PlayCatalogReply(null, fault = fault)) }
            try {
                clock.later(10000) { fail("timeout") }
                val subs=requests.first().kind in playSubscriptionKinds
                val expectedType=if(subs) "subs" else "inapp"
                val receive: (PlayQuery)->Unit = { response ->
                    val reply = queries.remove(requestId)
                    if (reply != null) {
                        if (epoch != generation || refreshes[scope] != requestId || !c.ready) reply(PlayCatalogReply(null, fault = "superseded"))
                        else if (response.code != 0) reply(PlayCatalogReply(response.code, fault = "queryFailed"))
                        else {
                            val products = mutableListOf<Map<String, Any?>>()
                            val issues = mutableListOf<Map<String, Any?>>()
                            val expected = requests.map { it.sku }.toSet()
                            val malformed = response.products.size > 8 || response.unfetched.size > 8 || response.products.any { it.offers.size > 128 } || response.products.any { it.sku !in expected || it.type != expectedType } || response.unfetched.any { it.sku !in expected || it.type != expectedType }
                            if (malformed) reply(PlayCatalogReply(0, fault = "invalidResponse"))
                            else {
                                for (request in requests) {
                                    val found = response.products.filter { it.sku == request.sku }
                                    val missing = response.unfetched.filter { it.sku == request.sku }
                                    val selected = if (found.size == 1 && missing.isEmpty()) PlayCatalog.select(request, found.single()) else null
                                    if (selected != null) {
                                        val id = UUID.randomUUID().toString()
                                        selections[id] = Saved(scope, clock.now(), epoch, selected)
                                        products.add(PlayCatalog.row(selected, id))
                                    } else issues.add(mapOf("sku" to request.sku, "reason" to when {
                                        found.size > 1 || missing.size > 1 || (found.isNotEmpty() && missing.isNotEmpty()) -> "invalidResponse"
                                        found.isNotEmpty() -> "optionUnavailable"
                                        missing.isNotEmpty() -> "unfetched"
                                        else -> "missing"
                                    }, "unfetchedCode" to missing.singleOrNull()?.code))
                                }
                                // Bound native metadata; tokens never leave this manager.
                                selections.entries.removeAll { clock.now() - it.value.at !in 0..60000 }
                                while (selections.size > 1024) selections.remove(selections.keys.first())
                                reply(PlayCatalogReply(0, mapOf("products" to products, "issues" to issues, "responseCode" to 0)))
                            }
                        }
                    }
                }
                if(subs && c.feature("subscriptions")!=0) fail("queryFailed")
                else if(subs) c.querySubscriptions(requests.map{it.sku},receive) else c.query(requests.map{it.sku},receive)
            } catch (_: Exception) { fail("queryFailed") }
        }
    }
    /** Fresh query for future checkout; returns only a match, never dispatch authority. */
    fun revalidate(scope: String, id: String, callback: (Boolean) -> Unit) {
        val original = selections[id]
        if (original == null || original.scope != scope || original.generation != generation || clock.now() - original.at !in 0..60000) { callback(false); return }
        query(scope, listOf(original.selection.request)) { result ->
            val fresh = selections.values.singleOrNull { it.scope == scope }
            callback(result.fault == null && fresh?.selection == original.selection && fresh.generation == original.generation && clock.now() - original.at in 0..60000)
        }
    }
    /** Internal only. Caller must persist the submission marker before invoking. */
    fun selection(scope: String, id: String): PlaySelection? = selections[id]?.takeIf {
        it.scope == scope && it.generation == generation && client?.ready == true && clock.now() - it.at in 0..60000
    }?.selection
    /** Preflight only: selections must all be live in the same session and generation. */
    fun planOneTime(scope:String, ids:List<Pair<String,Int>>):List<OneTimeLine>? {
        if(ids.size !in 1..8 || ids.map{it.first}.distinct().size!=ids.size) return null
        val lines=ids.map{(id,quantity) ->
            val selected=selection(scope,id) ?: return null
            if(selected.offer.preorder || (quantity!=1 && selected.offer.offerId!=null)) return null
            OneTimeLine(selected.request.sku,selected.request.kind,quantity)
        }
        return lines.takeIf{OneTimePlan.compatible(it)}
    }
    // One process-wide sheet. A launch response of OK only means the sheet
    // opened. Keep the observer until a purchase update or bounded timeout.
    fun launchPermanent(scope:String,id:String,expected:PlaySelection,account:String,
                        host:()->android.app.Activity?,callback:(Int?,PlayReceiptBatch?)->Unit) {
        if (permanentResult!=null) { callback(null,null);return }
        var finished=false
        var crossed=false
        var launched=false
        var early:PlayReceiptBatch?=null
        fun finish(code:Int?,batch:PlayReceiptBatch?) {
            if(finished) return
            finished=true
            permanentResult=null
            callback(code,batch)
        }
        permanentResult={ update ->
            if(crossed && (update.code!=0 || update.receipts.any { expected.request.sku in it.products })) {
                if(launched) finish(0,update) else if(early==null) early=update
            }
        }
        try {
            clock.later(240000) { finish(null,null) }
            launchSelected(scope,id,expected,account,{
                if(finished) null else host()?.also { crossed=true }
            }) { code ->
                if(code!=0) finish(code,null)
                else { launched=true; early?.let { finish(0,it) } }
            }
        } catch(_:Exception) { finish(null,null) }
    }
    fun launchSelected(scope: String, id: String, expected: PlaySelection, account: String,
                       host: () -> android.app.Activity?, callback: (Int?) -> Unit) {
        val saved = selections[id]
        val c = client as? PlayPurchaseClient
        if (expected.offer.preorder || expected.request.kind in playSubscriptionKinds || saved == null || selection(scope,id) != expected || c == null || messageBusy || scope in launchFences) { callback(null); return }
        selections.remove(id); launchFences[scope]=id
        val epoch = generation; var finished = false
        fun done(code: Int?) { if (!finished) { finished = true; if(launchFences[scope]==id) launchFences.remove(scope); callback(code) } }
        try {
            clock.later(10000) { done(null) }
            c.launch(expected, account, {
                if (!finished && launchFences[scope]==id && generation == epoch && client?.ready == true && clock.now() - saved.at in 0..60000) host() else null
            }, ::done)
        } catch (_: Exception) { done(null) }
    }
    /** Internal coordinator has already persisted the submission marker. No public channel. */
    fun launchSubscriptionSelected(scope:String,id:String,expected:PlaySelection,account:String,replacement:PlayReplacement?,host:()->android.app.Activity?,callback:(Int?)->Unit) {
        val saved=selections[id];val c=client as? PlaySubscriptionClient
        if(expected.request.kind !in playSubscriptionKinds || saved==null || selection(scope,id)!=expected || c==null || messageBusy || scope in launchFences ||
            runCatching{client?.feature("subscriptions")}.getOrNull()!=0 || (replacement!=null && runCatching{client?.feature("subscriptionsUpdate")}.getOrNull()!=0)) {callback(null);return}
        selections.remove(id);launchFences[scope]=id
        val epoch=generation;var finished=false
        fun done(code:Int?) {if(!finished){finished=true;if(launchFences[scope]==id)launchFences.remove(scope);callback(code)}}
        try {
            clock.later(10000){done(null)}
            c.launchSubscription(expected,account,replacement,{
                if(!finished && launchFences[scope]==id && generation==epoch && client?.ready==true && clock.now()-saved.at in 0..60000) host() else null
            },::done)
        } catch(_:Exception){done(null)}
    }
    /** Queries supply positive observations only; absence never revokes. */
    fun ownership(callback: (PlayOwnership) -> Unit) {
        if(ownershipBusy) { callback(PlayOwnership(emptyList(),false,false,true)); return }
        ownershipBusy=true
        ensureReady { ready ->
        val c = client as? PlayPurchaseClient
        if (!ready.ok || c == null) { ownershipBusy=false; callback(PlayOwnership(emptyList(),false,false,true)); return@ensureReady }
        val epoch = generation; val start = updatesEpoch
        val replies = mutableMapOf<String,PlayReceiptBatch>(); var finished = false
        fun done() {
            if (finished) return
            finished = true; ownershipBusy=false
            val same = epoch == generation && client?.ready == true
            val stable = same && start == updatesEpoch && !inboxOverflow
            val inapp = replies["inapp"]; val subs = replies["subs"]
            val receipts = (if(same) purchaseInbox.toList() else emptyList()) + (if(same) listOfNotNull(inapp).filter { it.code == 0 }.flatMap { it.receipts } else emptyList())
            callback(PlayOwnership(receipts.take(384),stable && inapp?.code == 0,stable && subs?.code == 0,!stable || inapp?.code != 0 || subs?.code != 0))
        }
        try {
            clock.later(10000) { done() }
            for (type in listOf("inapp","subs")) c.owned(type) { result ->
                if (!finished && type !in replies) {
                    replies[type] = if(result.receipts.size <= 128) result else PlayReceiptBatch(null)
                    if(replies.size == 2) done()
                }
            }
        } catch (_: Exception) { done() }
    }
    }
    /** Fresh ownership query only: never use the callback inbox as settlement evidence. */
    fun acknowledgementSnapshot(callback:(PlayAckSnapshot?)->Unit) = freshOwnership("inapp",callback)
    fun subscriptionOwnership(callback:(PlayAckSnapshot?)->Unit) = freshOwnership("subs",callback)
    private fun freshOwnership(type:String,callback:(PlayAckSnapshot?)->Unit) = ensureReady { ready ->
        val c=client as? PlayPurchaseClient
        if(!ready.ok || c==null) { callback(null);return@ensureReady }
        val epoch=generation;val update=updatesEpoch;var finished=false
        fun done(value:PlayAckSnapshot?) { if(!finished) {finished=true;callback(value)} }
        try {
            clock.later(10000) { done(null) }
            c.owned(type) { batch ->
                done(if(epoch==generation && update==updatesEpoch && client?.ready==true && batch.code==0 && batch.receipts.size<=128)
                    PlayAckSnapshot(epoch,update,clock.now(),batch.receipts.toList(),type) else null)
            }
        } catch(_:Exception) { done(null) }
    }
    fun acknowledgementSnapshotCurrent(snapshot:PlayAckSnapshot):Boolean = client?.ready==true && snapshot.generation==generation && snapshot.updateEpoch==updatesEpoch && clock.now()-snapshot.at in 0..10000 && !snapshot.consumed
    /** Caller already reserved durable dispatch. Null is uncertain, never confirmed. */
    fun acknowledge(snapshot:PlayAckSnapshot,receipt:PlayReceipt,allowed:()->Boolean,callback:(Int?)->Unit) {
        val c=client as? PlayAcknowledgementClient
        if(c==null || snapshot.type!="inapp" || !acknowledgementSnapshotCurrent(snapshot) ||
            snapshot.receipts.count {it.token==receipt.token}!=1 || snapshot.receipts.none {it===receipt} || (receipt.state!=1 || receipt.pendingUpdate!=null) || receipt.acknowledged || !allowed()) {callback(null);return}
        snapshot.consume()
        var finished=false
        fun done(code:Int?) {if(!finished){finished=true;callback(code)}}
        try {
            clock.later(10000) {done(null)}
            c.acknowledge(receipt.token) { code -> done(if(snapshot.generation==generation && client?.ready==true) code else null) }
        } catch(_:Exception) {done(null)}
    }
    /** Requires a previously reserved consume lease. An acknowledged but unconsumed item may still be consumed. */
    fun consume(snapshot:PlayAckSnapshot,receipt:PlayReceipt,allowed:()->Boolean,callback:(Int?)->Unit) {
        val c=client as? PlayConsumptionClient
        if(c==null || snapshot.type!="inapp" || !acknowledgementSnapshotCurrent(snapshot) || snapshot.receipts.count{it.token==receipt.token}!=1 ||
            snapshot.receipts.none{it===receipt} || (receipt.state!=1 || receipt.pendingUpdate!=null) || !allowed()) {callback(null);return}
        snapshot.consume()
        var finished=false
        fun done(code:Int?) {if(!finished){finished=true;callback(code)}}
        try {
            clock.later(10000){done(null)}
            c.consume(receipt.token){code -> done(if(snapshot.generation==generation && client?.ready==true) code else null)}
        } catch(_:Exception){done(null)}
    }
    private var messageBusy=false
    fun messages(host:()->android.app.Activity?,callback:(PlayCatalogReply)->Unit) {
        if(messageBusy || permanentResult!=null || launchFences.isNotEmpty()){callback(PlayCatalogReply(null,fault="busy"));return}
        messageBusy=true
        var finished=false
        fun done(changed:Boolean?) {
            if(finished)return
            finished=true
            messageBusy=false
            callback(if(changed==null) PlayCatalogReply(null,fault="unavailable")
                else PlayCatalogReply(0,mapOf("refreshRequired" to changed)))
        }
        clock.later(60000){done(null)}
        ensureReady { state ->
            if(finished)return@ensureReady
            val c=client
            val before=generation
            val activity=host()
            if(!state.ok || permanentResult!=null || activity==null || c==null || !c.ready || launchFences.isNotEmpty()) {
                done(null);return@ensureReady
            }
            try { c.messages(activity) { changed ->
                done(if(before==generation && c.ready && host()===activity) changed else null)
            }}catch(_:Exception){done(null)}
        }
    }
    // Country is queried on demand, never cached, logged or added to the ledger.
    private var countryBusy = false
    fun storefrontCountry(callback: (PlayCatalogReply) -> Unit) {
        if (countryBusy) { callback(PlayCatalogReply(null, fault="busy")); return }
        countryBusy=true
        var finished=false
        fun done(reply: PlayCatalogReply) { if(!finished) { finished=true; countryBusy=false; callback(reply) } }
        ensureReady { state ->
            if (!state.ok) { done(PlayCatalogReply(state.code,fault=state.fault)); return@ensureReady }
            val c=client
            val epoch=generation
            if(c==null) { done(PlayCatalogReply(null,fault="disconnected")); return@ensureReady }
            clock.later(10000) { done(PlayCatalogReply(null,fault="timeout")) }
            try { c.country { code, country ->
                if(epoch!=generation || !c.ready) done(PlayCatalogReply(null,fault="disconnected"))
                else if(code!=0 || country==null || !country.matches(Regex("[A-Z]{2}"))) done(PlayCatalogReply(code,fault="queryFailed"))
                else done(PlayCatalogReply(0,mapOf("countryCode" to country)))
            } } catch(_:Exception) { done(PlayCatalogReply(null,fault="queryFailed")) }
        }
    }
    fun features(callback: (PlayCatalogReply) -> Unit) = ensureReady { state ->
        if (!state.ok) callback(PlayCatalogReply(state.code, fault = state.fault))
        else {
            val c = client
            val codes = runCatching { listOf("subscriptions", "subscriptionsUpdate", "productDetails").associateWith { c!!.feature(it) } }.getOrNull()
            if (codes == null) callback(PlayCatalogReply(null, fault = "queryFailed"))
            else callback(PlayCatalogReply(0, mapOf("features" to codes, "verificationKeyConfigured" to verificationKey.available)))
        }
    }
}
