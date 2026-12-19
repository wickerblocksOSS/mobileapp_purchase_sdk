# Integrating the headless SDK

Version 1.0.0-dev.58 supports integration testing with sandbox products and test accounts.

## Install

After publication, add the plugin to your app with Flutter.

```sh
flutter pub add mobileapp_purchase_sdk:1.0.0-dev.58
```

For local testing, extract the ZIP into a folder named `mobileapp_purchase_sdk` beside
your app, add this dependency to your app's pubspec.yaml and run `flutter pub get`.

```yaml
dependencies:
  flutter:
    sdk: flutter
  mobileapp_purchase_sdk:
    path: ../mobileapp_purchase_sdk
```

## Hosts

Candidate minimums: Flutter 3.44.0 / Dart 3.12.0, iOS 15, Android API 24, Android compile/target 36, JDK 17, AGP 9.2.1, Gradle 9.4.1 with built-in Kotlin. These are unqualified; see SUPPORT.md. For iOS install Xcode and the selected Flutter CocoaPods or SwiftPM integration; use an actual signed app with a configured App Store Connect bundle and store products for catalog tests. For Android use a compatible Android SDK and a signed Play test-track app with the matching application ID, licensed test account and configured products/options. Debug registration is not evidence that a store listing is usable. Do not change existing product IDs to match sample identifiers.

## Lifecycle

Initialize Flutter bindings before calling the facade. Build a `PurchaseSdkConfig` using the actual provider, environment and app ID; see the [configuration example](../../README.md) for a complete constructor. Create one `PurchaseSession` with an opaque non-secret context ID. Await `initialize()`, inspect `capabilities()` and `diagnostics()`, query catalog if appropriate, then `dispose()` in a finally block. Call `resume()` on foreground return while the session is active to inspect status; it is not a fresh store reconciliation. On context change dispose and create a new session; a context string is not trusted account binding. Do not retry checkout after an uncertain operation. Do not cache session selections for later checkout. Disposing a Flutter session does not stop process-owned native work.

## Store environment

Pass `StoreEnvironment.production` in Dart and `"production"` in the native binding for live App Store or Google Play purchases. Match both sides for Apple sandbox and TestFlight (`test`), local StoreKit testing (`xcode`) and Play license testing (`test`). Changing the environment also changes `installationHash`. Pin the corresponding trusted hash for each environment. The SDK setting alone cannot prevent a real charge. See [production setup](../../README.md#production-setup).

## Storage and configuration

The mobile plugin runs SQLite schema v8 in memory with memory-only temporary storage and journaling. Transaction metadata, entitlements, history, pending work and all other ledger rows are included in each encrypted snapshot. The private file is `mobileapp_purchase_sdk/ledger.sqlite` under Application Support on iOS (excluded from backup) or noBackupFilesDir on Android. Only `DatabaseLocationPolicy.managedPrivate` is supported.

A single writer holds the file lock. After a write commits in memory, the plugin seals the complete snapshot, syncs a temporary file, atomically replaces the ledger and syncs its directory before reporting success. Failure blocks further use of that connection. The file can contain either committed version after a crash during replacement. Reopen and reconcile before retrying operations. Memory usage and write cost grow with the ledger. Measure both on your largest expected purchase history.

Each save encapsulates a fresh secret with ML-KEM-768. HKDF-SHA256 combines that secret and 32 additional random secret bytes, binding the domain and encapsulation. AES-256-GCM encrypts the rows with a fresh 96-bit nonce and a 128-bit tag. Android wraps the ML-KEM seed and additional secret per snapshot with an Android Keystore AES-256-GCM key. iOS holds the installation seed and secret in a nonsynchronizing, device-only Keychain item available after first unlock. Native purchase proofs retain their separate protection. Dart receives no storage keys.

Unavailable keys, malformed data and unexpected plaintext databases block opening. There is no plaintext fallback. This protects stored ledger contents, not a running compromised process, file size, deletion or replay of a complete previously valid snapshot. Store verification remains necessary. Android WorkManager receives only an opaque job ID.

Both targets include the portable C implementation from [mlkem-native v1.0.0](https://github.com/pq-code-package/mlkem-native/tree/v1.0.0), used under MIT. Its upstream license accompanies each native source tree. Android requires the NDK and CMake 3.18 or newer.

Apple and Google permanent checkout support `VerificationMode.local`. Server-backed and hybrid checkout remain gated. See the verification adapter below. Local needs no backend contract reference; other modes require an opaque `backendContractRef` (not a credential or endpoint). `OfflinePolicy.boundedTerm` requires `maxOfflineSeconds`. Ledger encryption is automatic and independent of `EvidencePolicy.nativeProtected`. Supply the Play public verification key through native account configuration. Never embed Apple signing keys, Google service account credentials or external provider secrets. No developer key can bypass the gate. The optional Python reference backend in the full source is synthetic, not a service deployment.

## Delivery policies

Define stable logical product keys and exact store refs. Optional entitlement mappings associate multiple independent grants with one benefit. Both bound permanent paths use `DeliveryPolicy.sdkManaged`. The other delivery modes remain gated. Consumables require a host-owned durable idempotency key and atomic benefit receipt: store the delivery identity and apply the benefit in the same host transaction, return the same confirmation on replay, then permit verified settlement. Never grant based on a purchase callback, catalog price, SQLite flag, fake, or missing/unknown state. Refund/reversal adjustments are distinct idempotent facts; host owns wallet and negative balance policy. Restore current ownership, historical observations, recovery, and reconciliation are distinct. See the platform-specific operations below.

## Standalone integration

Use a fresh Android, iOS or dual-platform Flutter host. Use the [V1 quickstart](../../README.md) for the initial registration check. Avoid starting competing settlement workers.

## Apple non-consumables

Use an iOS 15+ host with StoreKit 2. The example shows the live App Store binding. Keep live checkout disabled until device qualification is complete. Configure local verification, managed private storage, native protected evidence and one or more SDK-managed non-consumables with named entitlements. Use the same product keys and exact SKU strings in Swift and Dart. Keep a stable, nonzero app account UUID for each authenticated user. The host owns the account mapping. Use a fresh opaque handle for each login and supply it to the Flutter session as contextId. Do not pass the account token through Flutter.

From the native host on the main actor, import UIKit and mobileapp_purchase_sdk. Supply the active scene, a trusted copy of the matching PurchaseSdkConfig.installationHash including its psdk-config-v1 prefix, and the authenticated user's token. The following Swift snippet uses host-provided variables.

```swift
try StorePurchasesIosPlugin.bindApplePurchases(
    contextID: sessionHandle,
    installationHash: expectedInstallationHash,
    environment: "production", // Use "test" for TestFlight or Apple sandbox and "xcode" for local StoreKit tests.
    accountToken: authenticatedAccountToken,
    products: ["lifetime": "com.example.lifetime"],
    entitlementKeys: ["lifetime": ["premium"]],
    scene: activeWindowScene
)
```

Use `StoreEnvironment.xcode` and the native value `"xcode"` only for local Xcode StoreKit testing. The host must pin the configuration independently. Never bind a handle, token or catalog solely because a channel request supplied it. Call StorePurchasesIosPlugin.clearApplePurchases() on logout or account replacement before installing another binding. The SDK supports one active native binding per process. Existing ledgers reject changes to the pinned mapping.

After initializing the session, call appleRecovery() on startup and foreground return. It does not prompt for store sign-in. Query products, display the localized price and use the fresh selection from the chosen offer. Invoke the following only from the user's Buy action.

```dart
final result = await session.purchase(PurchaseRequest(
  context: config.context,
  operationId: operationId,
  productKey: 'lifetime',
  product: offer.product,
  selectionFingerprint: offer.selectionFingerprint,
  quantity: 1,
  configRevision: config.revision,
));
```

Persist a unique operation ID for each intended purchase. Never start a new attempt just because a reply was lost. Cancellation and failedBeforeSubmission do not authorize access. Pending requests need later recovery after approval. An uncertain submission requires review if its association cannot be established.

Use await session.appleRecovery(synchronize: true) only from an explicit Restore action. This may prompt the user. The result lists positively observed, delivered product keys from current entitlements after checking revocations. Each StoreKit enumeration is bounded to 128 results. Show partial coverage if truncated or rejected is nonzero. Absence alone cannot establish a refund. The void methods restorePurchases() and recover() discard the report. General entitlement queries, remote checkout, family sharing and consumable checkout remain gated in this facade.

## Play non-consumables

For live Google Play purchases, use the production application ID and the Play public verification key for that package. For testing, use a license tester with a test payment method. On Android, use a dedicated permanent SKU with one purchase option and one named benefit. Receipt signatures do not establish the environment or purchase option. Never reuse that SKU for rentals, consumables or other terms. Use local verification, native protected evidence and sdkManaged delivery. Keep production disabled pending real device qualification.

In your Android Application implement dev.storepurchases.android.PlayPermanentHost. Its accessors can be called from the main thread or worker threads. Use trusted native configuration and the authenticated account. Keep a stable PlayPermanentAccount instance while signed in. Publish a new instance and fresh session handle when switching accounts. Clear the old instance on logout. The worker needs the same durable account association when the application starts without a Flutter engine.

The following Kotlin snippet shows the live Google Play binding after native authentication. Supply the host variables independently. The installation hash includes the psdk-config-v1 prefix and must equal the Flutter configuration's installationHash. Use the same opaque session handle for the Flutter contextId. The obfuscated account ID must be stable for that user, contain 1–64 letters, digits, hyphens or underscores, and contain no personal data.

```kotlin
val account = PlayPermanentAccount(
    handle = sessionHandle,
    installationHash = trustedInstallationHash,
    packageName = applicationContext.packageName,
    environment = "production", // Use "test" with Play license testers and test payments.
    obfuscatedAccountId = stableObfuscatedAccountId,
    verificationPublicKey = playPublicKeyBase64,
    products = mapOf(
        "lifetime" to PlayPermanentProduct("lifetime_sku", "buy", "premium")
    )
)
```

Implement the three host methods.

- activePlayAccount() returns the current instance or null. The default worker scope resolver checks both persisted context and configuration.
- acknowledgementTimeMillis() returns trusted epoch milliseconds or null if unavailable.
- acknowledgementDeadlineMillis(sku, purchasedAt, observedAt) returns a trusted absolute deadline for an unacknowledged purchase. Account for delayed approvals and the actual test environment. Return null when undetermined. The delivery write then waits for a later refresh. Do not use a new rolling deadline on every retry.

After native account recovery, call PlayAcknowledgementWork.recover(applicationContext, null) with a completion callback. Pass each non-null cursor back as the second argument until the result is null. This bounded scan repairs interrupted WorkManager scheduling. Report failures and retry recovery after restoring account and storage access. Only the opaque job ID is scheduled. The worker independently verifies fresh Play ownership and the stored proof.

Initialize the Flutter session and call await session.playOwnership() on startup and foreground return. Use the same Buy example as on iOS with a fresh Google catalog offer and the configured purchaseOptionId. Use a unique stable operation ID. Only a focused live Activity can launch. A pending or uncertain checkout confers no access. On itemAlreadyOwned, read the refreshed ownership report before changing the UI. Never resubmit automatically. One unresolved checkout can block new presentations until resolved.

The report includes productKeys, pending, awaitingAcknowledgement, rejected, truncated and revision. Counts refer to the current query. A verified delivered product may still await acknowledgement. Missing ownership alone cannot revoke a benefit. For a single product use await session.queryOwnership(product). A matching account and configuration are required. The general readiness flags remain false.

## Backend verification

Configure an account, a backend contract reference and either serverBacked or hybrid before initialization. Local remains independent and cannot open this verifier. The authenticated host must bind the subject, store, application, environment, configuration hash and session to the active backendEpoch. Never use a session reference or a digest as authentication. The backend must approve the configured product and verification policy independently.

```dart
final verifier = session.backendVerification(
  scope: authenticatedScope,
  transport: transport,
  journal: journal,
  trustedNowMs: clock,
  local: hybrid ? readVerifiedNativePurchase : null,
);
final first = await verifier.verify(
  target: transactionRef,
  sku: sku,
  requestId: nextRequestId(),
  evidence: protectedLocator,
);
// Later, after the indicated retry interval or a provider event
final latest = await verifier.verify(
  target: transactionRef,
  sku: sku,
  requestId: nextRequestId(),
);
```

Supply a VerificationTransport bound to the SKU or resolve it from the target in the authorized broker. Submit only an opaque BackendEvidenceRef. The broker independently checks access to the protected evidence. Keep raw receipts and credentials outside Dart. Authenticate the active scope before and after each exchange. Use an approved TLS endpoint with strictly bounded and validated JSON. Each request gets a fresh ID. Retain unresolved targets and schedule bounded retries under the configured retry policy. Retry a failed submission with the original locator if ingestion is unknown. A pending transaction needs a status read. A rejected or revoked transaction is denied. Escalate disagreement and invalid responses for independent reconciliation. Absence alone never establishes revocation.

Implement VerificationJournal in trusted host storage. Read the latest (version, digest) by scope.streamDigest and the record by that stream and target in one snapshot. Return (version: 0, digest: null, record: null) only for a new stream. Persist the complete returned record and version/digest in one transaction conditioned on the current binding and expected stream version. Return false on a race. Retain the watermark across logout. Reject corrupt or unavailable storage. Provide a trusted monotonic UTC clock. Recreate the verifier after account replacement.

Hybrid requires a fresh verified native result for that account, canonical target and SKU. Only a status timeout with an explicitly configured boundedTerm policy permits reuse of a matching latest verified record before both expiry limits. A cached result has no completion owner. Server-backed mode always requires the backend. Neither mode grants, finishes or acknowledges through this API. Never use a result as a settlement instruction. Keep checkout in an independently configured local installation until remote delivery and ownership policies are approved.

The full source contains examples/reference_backend/permanent_endpoint.py. Its adapters use synthetic provider formats. Replace fixture verification and normalization with approved provider clients before live use. Use separate authorization and provider evidence resolution outside the request body. A status read requires a previously bound claim.

## One-time acquisitions

After initialization use an account-scoped session with negotiated commands. The existing purchase method still addresses single permanent products. For other one-time purchases implement AcquisitionHost in your trusted integration. No consuming app or backend service is bundled. The host must authorize the product, account and settlement owner. The package does not register a second store listener.

```dart
final purchases = session.acquisitions(host);
final attempt = await purchases.checkout(lines, preorder: false);
// Use a verified transaction reference from the host observer, never an attempt ID.
final progress = await purchases.reconcile(
  transactionRef,
  deliverThrough: {itemId: 1},
);
// Once the rest of the units can be delivered
final result = await purchases.reconcile(transactionRef);
```

- The host launch method journals an operation before presentation and validates current selections, quantities, eligibility, UI focus and the active session. A Play cart uses the same operation ID on every line. The store determines the actual units. Do not infer ownership from presentation or correlate an outside-app update to an open checkout.
- Read verified evidence together with the current checkpoint under the canonical store transaction identity. Use stable line IDs and the same acquisition origin across callbacks and recovery. Protect against rebinding across accounts and devices. Never use caller-supplied booleans as proof. Require server verification for Play bundles, preorders and rentals. A hybrid decision also needs independent local agreement. A timed-out or unavailable read conveys no revocation.
- Return explicit cumulative refunded units for every line. Use a monotonically increasing provider revision and verified reversal evidence for a decrease. Only authorize a new consumable credit after checking fresh checkout provenance or authoritative delivery history. Reconcile a recovered transaction only after restoring its checkpoint. Store raw proof outside Dart.
- A partial request specifies cumulative totals for every line, including zero for deferred lines. Omitting limits requests all eligible units. Persist the complete checkpoint and changes under one transaction. Check the expected checkpoint, proof revision, expiry and active epoch again before commit. Reject concurrent changes. Enforce uniqueness of each change key. Apply the signed delta to that transaction and item only. Never treat a positive reversal as another purchase. An application or backend owns any balances.
- In that same commit persist the completion intent, if present. Route it to exactly one approved owner. Recheck eligibility immediately before dispatch, suspend obsolete jobs on adjustments and reconcile uncertain dispatches before retrying. Native delivery records must be fully confirmed before consumption or finish. Reconcile after startup and on provider updates. A conflict requires a fresh read. Maintain a trusted clock across restarts.
- Evaluate access against the recorded expiry even when offline. Refresh family access before freshUntil and withdraw only the affected source on revocation. A fresh recipient decision can renew that bound through the checkpoint without a second credit. The SDK does not schedule timers. Rental settlement and family settlement are withheld. The support table lists the remaining provider restrictions.

A nonzero refund holds further credits and completion. During partial delivery, debit only the amount already delivered above the remaining verified quantity. A native partial receipt with an adjustment stays held for host reconciliation. Do not issue a fresh intent to work around the hold.

## Subscriptions

Use an initialized session with a configured account. Local Apple mode requires verified native evidence. Play requires server-backed or hybrid verification. In hybrid mode the host must confirm independent local agreement. An authenticated host integration is required before checkout. Neither a catalog quote nor a checkout result establishes access.

```dart
final subscriptions = session.subscriptions(host);
final view = await subscriptions.recover();
final active = view.sources['premium']?.isNotEmpty ?? false;
final options = await subscriptions.offers(product);
// Display the exact returned terms. Only proceed on an explicit selection.
final attempt = await subscriptions.purchase(operationId, selectedOffer);
```

Implement SubscriptionHost with the following responsibilities.

- Bind the session epoch, installation, subject, provider, environment and catalog to the active authenticated account. Recheck that binding before every write and purchase. Use trusted UTC time with a persistent rollback guard.
- Return independently verified status updates and the current checkpoint in one consistent read. Use one stable chainRef per independently renewed plan or fixed term. Give a replacement its own reference and the verified predecessor and effective date. Use a new reference for each overlapping fixed-term purchase. Preserve signed revision ordering. Scope references across app and account boundaries. Never supply receipt data, credentials or provider tokens in Dart.
- Supply a verified start, paid expiry, status and freshness bound. Grace requires its own end. For prepaid top-ups include the authorized extension time. For installment terms include initial, subsequent and remaining payments. Commitment counts cannot extend the paid interval. Include all affected predecessors in the first recovery batch. A missing row never proves revocation.
- Compare the expected checkpoint, current account and evidence inside commit. Persist the complete replacement checkpoint, source membership and any necessary delivery or completion jobs atomically. Apply a benefit only on the transition from zero sources to one or more sources. Remove it only after the last source stops covering it. Never use the returned view past nextCheck. Reconcile at that boundary, at startup, on resume, after a store update and after account replacement. Drop the view on retirement. If the clock, authority or storage is unavailable, withhold access until verification succeeds.
- Supply operation-scoped eligible offers with exact prices, terms, fingerprints and expiry. Authorize offers, replacements, upgrades and prepaid extensions independently at launch. Use a durable idempotency journal before presentation. Recheck the original group, ownership and linked token before a plan change. Pass predecessor and change together to purchase. Keep promotional authorization native. A timeout requires reconciliation before any retry.
- For Apple, call StorePurchasesIosPlugin.bindSubscriptionScene with the active UIWindowScene and clear it when disconnected. Call manageAppleSubscriptions or redeemAppleOfferCode only from a user action. For Play, the host can open the URI from managePlaySubscription. Call showPlayBillingMessages on a focused activity. A true return from a presentation method requests recovery. Always process verified transactions independently of dismissal.

The internal native adapters are not a bundled SubscriptionHost. Connect your trusted store and backend integration to its read, commit, offers and launch methods. No account service, production signing service or automatic background scheduler ships with this SDK.

## External billing

External billing is disabled.
