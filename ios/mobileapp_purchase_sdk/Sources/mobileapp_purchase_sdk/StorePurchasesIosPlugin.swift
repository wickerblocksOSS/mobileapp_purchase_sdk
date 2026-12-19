import Flutter
import Foundation

#if os(iOS) && canImport(StoreKit) && canImport(CryptoKit) && canImport(Security)
import UIKit
import CryptoKit
import StoreKit
#endif

/// Engine attachment, storage, catalog and opt-in permanent purchases.
public final class StorePurchasesIosPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    #if os(iOS) && canImport(StoreKit) && canImport(CryptoKit) && canImport(Security)
    @MainActor private static var permanentBinding: ApplePermanentBinding?
    @MainActor private static weak var presentationScene: UIWindowScene?


    /// Allows a subscription-only app to supply its foreground scene.
    @MainActor public static func bindSubscriptionScene(_ scene:UIWindowScene?) {
        presentationScene=scene
    }

    /// Call from trusted native account setup. Never accept an account token or
    /// the product allowlist directly from an unauthenticated channel request.
    @MainActor public static func bindApplePurchases(contextID:String, installationHash:String,
        environment:String, accountToken:UUID, products:[String:String],
        entitlementKeys:[String:[String]], scene:UIWindowScene) throws {
        clearApplePurchases()
        guard let app=Bundle.main.bundleIdentifier else { throw StorageFault.constraint }
        permanentBinding=try ApplePermanentBinding(handle:contextID,pin:installationHash,app:app,
            environment:environment,token:accountToken,products:products,benefits:entitlementKeys,
            sha:{ SHA256.hash(data:$0).map{String(format:"%02x",$0)}.joined() })
        presentationScene=scene
        bootstrapProcessOwner()
    }
    @MainActor public static func clearApplePurchases() {
        permanentBinding?.retire()
        permanentBinding=nil
        presentationScene=nil
    }

    @MainActor private func runApple(_ request:WireProtocol.Request,_ attachment:String,
                                     _ pin:String) async -> [String:Any] {
        guard let binding=Self.permanentBinding,binding.handle==request.contextId,
              binding.pin==pin,storage.snapshot().state=="ready" else { return Self.catalogFailure(request,"notReady") }
        let authorized:()->Bool = { [weak self] in
            guard let self=self, self.attachment==attachment, self.negotiated, binding.current(),
                  self.owner.applePin(attachment,request)==pin else { return false }
            if request.method=="recoverPurchases" { return true }
            guard let scene=Self.presentationScene else { return false }
            return scene.activationState == .foregroundActive && scene.windows.contains(where:{$0.isKeyWindow})
        }
        guard authorized(),let work=owner.beginWork("applePermanent") else {
            return Self.catalogFailure(request,"notReady")
        }
        defer { _=owner.finishWork(work) }
        do {
            let db=storage
            let evidence:ProtectedEvidence=try await withCheckedThrowingContinuation { continuation in
                db.perform({ s -> ProtectedEvidence in
                    let ledger=try s.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")
                    return ProtectedEvidence(vault:try KeychainEvidenceVault(ledgerId:ledger))
                },completion:{continuation.resume(with:$0)})
            }
            let now:()->Int64 = { Int64(Date().timeIntervalSince1970*1000) }
            let coordinator=ApplePermanentPurchases.native(db:db,evidence:evidence,scope:binding.scope,
                authorized:authorized,deliver:{ claim,tx in try binding.deliver(db,evidence,claim,tx,now:now()) })
            let route=ApplePermanentRoute(binding:binding,db:db,coordinator:coordinator,authorized:authorized,now:now)
            let payload=try await route.execute(request)
            guard authorized() else { return Self.catalogFailure(request,"contextMismatch") }
            return ["protocol":1,"requestId":request.requestId,"revision":NSNull(),"status":"ok","payload":payload]
        } catch {
            // The journal may have crossed submission. Never authorize a blind retry.
            return Self.catalogFailure(request,authorized() ? "notReady":"contextMismatch")
        }
    }
    #endif
    private let owner = ProcessOwner.shared
    private let storage: SQLiteStorage
    private var attachment: String? = nil
    private var negotiated = false
    private var eventsChannel: FlutterEventChannel?
    public override init() { storage = .shared; super.init(); attachment = owner.attach() }
    init(storage: SQLiteStorage) { self.storage = storage; super.init(); attachment = owner.attach() }
    deinit { if let id = attachment { owner.detach(id) } }
    /// Optional app-launch hook. Starts observation without purchase or sync prompts.
    public static func bootstrapProcessOwner() {
        _ = ProcessOwner.shared
        #if canImport(StoreKit) && os(iOS)
        if #available(iOS 15.0, *) { StoreKitEngine.shared.startObserving() }
        #endif
    }
    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "dev.storepurchases/ios/scaffold",
            binaryMessenger: registrar.messenger()
        )
        bootstrapProcessOwner()
        let plugin = StorePurchasesIosPlugin()
        registrar.addMethodCallDelegate(plugin, channel: channel)
        registrar.addMethodCallDelegate(plugin, channel: FlutterMethodChannel(name: WireProtocol.methods, binaryMessenger: registrar.messenger()))
        let events = FlutterEventChannel(name: WireProtocol.events, binaryMessenger: registrar.messenger())
        events.setStreamHandler(plugin); plugin.eventsChannel = events
        // Flutter invokes detachFromEngine only for a published plugin instance.
        registrar.publish(plugin)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let attachment = attachment else {
            result(FlutterError(code: "transport_unavailable", message: "Engine detached", details: nil)); return
        }
        if call.method == "request" {
            if let map = WireProtocol.map(call.arguments), let major = WireProtocol.integer(map["protocol"]), major != 1 {
                result(FlutterError(code: "unsupported_protocol", message: "Unsupported protocol major", details: nil)); return
            }
            guard let request = WireProtocol.Request(call.arguments),
                  let reply = owner.dispatch(attachment, negotiated: negotiated, request) ?? WireProtocol.reply(call.arguments) else {
                result(FlutterError(code: "invalid_arguments", message: "Invalid wire request", details: nil)); return
            }
            if request.method == "negotiate", reply["status"] as? String == "ok" { negotiated = true }
            #if canImport(StoreKit) && os(iOS)
            #if canImport(CryptoKit) && canImport(Security)
            if ["manageSubscriptions","redeemOfferCode"].contains(request.method) {
                guard request.payload.isEmpty else { result(catalogError(request,"invalidRequest"));return }
                Task { @MainActor in
                    func valid()->Bool {
                        self.attachment==attachment && self.owner.catalogSessionIsCurrent(attachment,negotiated:self.negotiated,request)
                    }
                    guard valid(),let scene=Self.presentationScene,scene.activationState == .foregroundActive,
                          let ticket=self.owner.beginWork("subscriptionUI") else { result(Self.catalogFailure(request,"notReady"));return }
                    defer { _=self.owner.finishWork(ticket) }
                    #if targetEnvironment(macCatalyst)
                    result(Self.catalogFailure(request,"unsupported"))
                    #else
                    guard #available(iOS 15.0,*), !ProcessInfo.processInfo.isiOSAppOnMac else {
                        result(Self.catalogFailure(request,"unsupported"));return
                    }
                    do {
                        if request.method=="manageSubscriptions" {
                            try await AppleSubscriptionUI.present(in:scene,redeem:false)
                        } else if #available(iOS 16.0,*) {
                            try await AppleSubscriptionUI.present(in:scene,redeem:true)
                        } else {result(Self.catalogFailure(request,"unsupported"));return}
                        guard valid(),Self.presentationScene===scene else { result(Self.catalogFailure(request,"contextMismatch"));return }
                        result(["protocol":1,"requestId":request.requestId,"revision":NSNull(),"status":"ok","payload":["refreshRequired":true]])
                    } catch {result(Self.catalogFailure(request,"storeUnavailable"))}
                    #endif
                }
                return
            }
            if negotiated,let pin=owner.applePin(attachment,request) {
                Task { @MainActor in result(await self.runApple(request,attachment,pin)) }
                return
            }
            #endif
            if request.method == "queryStorefrontCountry", #available(iOS 15.0, *),
               owner.catalogSessionIsCurrent(attachment, negotiated: negotiated, request) {
                guard request.payload.isEmpty else { result(catalogError(request, "invalidRequest")); return }
                Task { [weak self] in
                    let response: [String: Any]
                    do {
                        let country = try await StoreKitEngine.storefrontCountry()
                        response = ["protocol": 1, "requestId": request.requestId, "revision": NSNull(), "status": "ok", "payload": ["countryCode": country]]
                    } catch { response = Self.catalogFailure(request, "storeUnavailable") }
                    DispatchQueue.main.async {
                        guard let self = self, self.attachment == attachment,
                              self.owner.catalogSessionIsCurrent(attachment, negotiated: self.negotiated, request) else {
                            result(Self.catalogFailure(request, "contextMismatch")); return
                        }
                        result(response)
                    }
                }
                return
            }
            if request.method == "queryProducts", #available(iOS 15.0, *),
               owner.catalogSessionIsCurrent(attachment, negotiated: negotiated, request) {
                guard let app = Bundle.main.bundleIdentifier else { result(catalogError(request, "unsupported")); return }
                let products: [AppleCatalogRequest]
                do { products = try AppleCatalogRequest.decode(request.payload, appId: app) }
                catch { result(catalogError(request, "invalidRequest")); return }
                Task { [weak self] in
                    let response: [String: Any]
                    do {
                        let payload = try await StoreKitEngine.shared.catalog.refresh(products)
                        response = ["protocol": 1, "requestId": request.requestId, "revision": NSNull(), "status": "ok", "payload": payload]
                    } catch AppleCatalogFault.staleOffer { response = Self.catalogFailure(request, "offerChanged") }
                    catch { response = Self.catalogFailure(request, "storeUnavailable") }
                    DispatchQueue.main.async {
                        guard let self = self, self.attachment == attachment,
                              self.owner.catalogSessionIsCurrent(attachment, negotiated: self.negotiated, request) else {
                            result(Self.catalogFailure(request, "contextMismatch")); return
                        }
                        result(response)
                    }
                }
                return
            }
            #endif
            if reply["status"] as? String == "ok" && request.method == "initialize" {
                storage.initialize { [weak self] status in
                    DispatchQueue.main.async {
                        guard let self = self, self.attachment == attachment else {
                            result(FlutterError(code: "transport_unavailable", message: "Engine detached", details: nil)); return
                        }
                        // Revalidate after asynchronous work, never revive a closed session.
                        guard let current = self.owner.dispatch(attachment, negotiated: self.negotiated, request) else {
                            result(FlutterError(code: "transport_unavailable", message: "Session unavailable", details: nil)); return
                        }
                        result(self.withStorage(current, status))
                    }
                }
                return
            }
            if request.method == "resume" { result(withStorage(reply, storage.snapshot())); return }
            result(reply); return
        }
        guard call.method == "scaffoldStatus" else {
            result(FlutterMethodNotImplemented)
            return
        }
        guard call.arguments == nil else {
            result(FlutterError(code: "invalid_arguments", message: "No arguments expected", details: nil))
            return
        }
        result("not_ready")
    }
    private static func catalogFailure(_ request: WireProtocol.Request, _ code: String) -> [String: Any] {
        ["protocol": 1, "requestId": request.requestId, "revision": NSNull(), "status": "error", "error": ["code": code, "retryable": code == "storeUnavailable" || code == "offerChanged", "requiresUserAction": false]]
    }
    private func catalogError(_ request: WireProtocol.Request, _ code: String) -> [String: Any] { Self.catalogFailure(request, code) }
    private func withStorage(_ reply: [String: Any], _ status: StorageSnapshot) -> [String: Any] {
        guard reply["status"] as? String == "ok", var payload = reply["payload"] as? [String: Any] else { return reply }
        var updated = reply; payload["storage"] = status.wire; updated["payload"] = payload
        return updated
    }
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        guard attachment != nil, let event = WireProtocol.event(arguments) else {
            return FlutterError(code: "invalid_arguments", message: "Invalid event subscription", details: nil)
        }
        events(event)
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? { nil }
    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        if let id = attachment { owner.detach(id) }
        attachment = nil; negotiated = false
        eventsChannel?.setStreamHandler(nil); eventsChannel = nil
    }
}
