package dev.storepurchases.android

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Engine attachment, storage, catalog and opt-in permanent purchases. */
class StorePurchasesAndroidPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private val owner = ProcessOwner.shared
    private var appContext: Context? = null
    private var billing: PlayBillingManager? = null
    private val catalogScopes = mutableSetOf<String>()
    private val activityFence = PlayActivityFence()
    private var storage: SQLiteStorage? = null
    private var attachment: String? = null
    private var negotiated = false
    private var activity: ActivityPluginBinding? = null
    private var channel: MethodChannel? = null

    private var methods: MethodChannel? = null
    private var events: EventChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        clearChannels()
        attachment = owner.attach()
        appContext = binding.applicationContext
        storage = SQLiteStorage.shared(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, "dev.storepurchases/android/scaffold")
            .also { it.setMethodCallHandler(this) }
        methods = MethodChannel(binding.binaryMessenger, WireProtocol.METHODS).also { it.setMethodCallHandler(this) }
        events = EventChannel(binding.binaryMessenger, WireProtocol.EVENTS).also { it.setStreamHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        clearChannels()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding; activityFence.attach() }
    override fun onDetachedFromActivityForConfigChanges() { clearActivity() }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding; activityFence.attach() }
    override fun onDetachedFromActivity() { clearActivity() }
    private fun clearActivity() {
        attachment?.let { owner.setForeground(it, false) }; activity = null; activityFence.detach()
    }
    // Activity attachment alone does not establish resumed/foreground authority.
    private fun clearChannels() {
        clearActivity()
        catalogScopes.forEach { billing?.forget(it) }; catalogScopes.clear(); billing = null; appContext = null
        attachment?.let { owner.detach(it) }; attachment = null; negotiated = false
        channel?.setMethodCallHandler(null)
        methods?.setMethodCallHandler(null)
        events?.setStreamHandler(null)
        channel = null; methods = null; events = null; storage = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when {
            channel == null -> result.error("transport_unavailable", "Engine detached", null)
            call.method == "request" -> {
                val major = WireProtocol.map(call.arguments)?.let { WireProtocol.integer(it["protocol"]) }
                if (major != null && major != 1L) {
                    result.error("unsupported_protocol", "Unsupported protocol major", null)
                    return
                }
                val request = WireProtocol.Request.parse(call.arguments)
                if (request == null) { result.error("invalid_arguments", "Invalid wire request", null); return }
                if (request.method in setOf("queryProducts", "queryPlayCapabilities", "queryStorefrontCountry", "showBillingMessages")) {
                    handleCatalog(request, result)
                    return
                }
                val reply = attachment?.let { engine ->
                    owner.dispatch(engine, negotiated, request) { scope ->
                        catalogScopes.remove(scope)
                        billing?.forget(scope)
                    }
                } ?: WireProtocol.reply(call.arguments)
                if (request.method == "negotiate" && reply?.get("status") == "ok") negotiated = true
                val id = attachment
                val ledger = storage
                if(negotiated && id!=null && ledger!=null) {
                    val pin=owner.playPin(id,request)
                    if(pin!=null) { handlePermanent(id,ledger,request,pin,result);return }
                }
                if (reply?.get("status") == "ok" && request.method == "initialize" && id != null && ledger != null) {
                    ledger.initialize { status ->
                        Handler(Looper.getMainLooper()).post {
                            if (attachment != id) result.error("transport_unavailable", "Engine detached", null)
                            else {
                                val current = owner.dispatch(id, negotiated, request)
                                if (current == null) result.error("transport_unavailable", "Session unavailable", null)
                                else result.success(withStorage(current, status))
                            }
                        }
                    }
                    return
                }
                result.success(if (request.method == "resume" && ledger != null) withStorage(reply, ledger.snapshot()) else reply)
            }
            call.method != "scaffoldStatus" -> result.notImplemented()
            call.arguments != null -> result.error("invalid_arguments", "No arguments expected", null)
            else -> result.success("not_ready")
        }
    }
    private fun handlePermanent(id:String,ledger:SQLiteStorage,request:WireProtocol.Request,pin:String,result:MethodChannel.Result) {
        fun respond(payload:Map<String,Any?>?,code:String) {
            val envelope=mapOf("protocol" to 1,"requestId" to request.requestId,"revision" to null)
            result.success(if(payload!=null) envelope+mapOf("status" to "ok","payload" to payload)
                else envelope+mapOf("status" to "error","error" to mapOf("code" to code,
                    "retryable" to false,"requiresUserAction" to false)))
        }
        val app=appContext?.applicationContext
        val host=app as? PlayPermanentHost
        val account=runCatching { host?.activePlayAccount() }.getOrNull()
        if(app==null || host==null || account==null || account.installationHash!=pin || ledger.snapshot().state!="ready") {
            respond(null,"notReady");return
        }
        val work=owner.beginWork("playPermanent") ?: run { respond(null,"operationConflict");return }
        val fence=activityFence.ticket()
        val clock=AndroidPlayClock()
        fun complete(payload:Map<String,Any?>?,code:String) {
            if(owner.finishWork(work)) respond(payload,code)
        }
        try {
            val manager=billing ?: AndroidPlayOwner.shared(app).also { billing=it }
            PlayPermanentRoute(app,host,account,ledger,manager,request,clock::dispatch,
                { attachment==id && negotiated && owner.playPin(id,request)==pin },
                { activity?.activity?.takeIf { a ->
                    fence!=null && activityFence.permits(fence,a.hasWindowFocus() && !a.isFinishing && !a.isDestroyed,
                        Looper.myLooper()==Looper.getMainLooper())
                } },::complete).run()
        } catch(_:Exception) { complete(null,"notReady") }
    }
    private fun handleCatalog(request: WireProtocol.Request, result: MethodChannel.Result) {
        fun error(code: String, nativeCode: Int? = null) {
            result.success(mapOf("protocol" to 1, "requestId" to request.requestId, "revision" to null,
                "status" to "error", "error" to mapOf("code" to code, "retryable" to (code in setOf("transportUnavailable", "storeUnavailable", "timeout")),
                    "requiresUserAction" to false, "nativeCode" to nativeCode)))
        }
        val id = attachment; val context = appContext
        if (id == null || context == null || !owner.catalogSessionIsCurrent(id, negotiated, request)) { error("contextMismatch"); return }
        val scope = request.sessionId!!
        val products = if (request.method == "queryProducts") PlayCatalog.parse(request.payload, context.packageName) else null
        if (request.method == "queryProducts" && products == null || request.method != "queryProducts" && request.payload.isNotEmpty()) { error("invalidRequest"); return }
        if (scope !in catalogScopes && catalogScopes.size >= 1024) { error("operationConflict"); return }
        catalogScopes.add(scope)
        val manager = billing ?: AndroidPlayOwner.shared(context).also { billing = it }
        val complete: (PlayCatalogReply) -> Unit = { reply ->
            if (attachment != id || !owner.catalogSessionIsCurrent(id, negotiated, request)) { manager.forget(scope); error("contextMismatch") }
            else if (reply.payload != null) result.success(mapOf("protocol" to 1, "requestId" to request.requestId, "revision" to null, "status" to "ok", "payload" to reply.payload))
            else error(when (reply.fault) { "timeout" -> "timeout"; "superseded", "busy" -> "operationConflict"; "invalidRequest" -> "invalidRequest"; "invalidResponse" -> "transportUnavailable"; else -> "storeUnavailable" }, reply.code)
        }
        if(request.method=="showBillingMessages"){
            val ticket=activityFence.ticket()
            manager.messages({
                activity?.activity?.takeIf { a ->
                    ticket!=null && attachment==id && owner.catalogSessionIsCurrent(id,negotiated,request) &&
                    activityFence.permits(ticket,a.hasWindowFocus() && !a.isFinishing && !a.isDestroyed,
                        Looper.myLooper()==Looper.getMainLooper())
                }
            },complete)
            return
        }
        if (products != null) manager.query(scope, products, complete) else if (request.method == "queryStorefrontCountry") manager.storefrontCountry(complete) else manager.features(complete)
    }
    private fun withStorage(reply: Map<String, Any?>?, status: StorageSnapshot): Map<String, Any?>? {
        if (reply?.get("status") != "ok") return reply
        val payload = WireProtocol.map(reply["payload"]) ?: return reply
        return reply + ("payload" to (payload + ("storage" to status.wire())))
    }
    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
        val event = if (events == null) null else WireProtocol.event(arguments)
        // This is an unscoped transport diagnostic, never a ledger event.
        if (event == null) sink.error("invalid_arguments", "Invalid event subscription", null) else sink.success(event)
    }
    override fun onCancel(arguments: Any?) { /* No retained sink or observer. */ }
}
