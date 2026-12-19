# Mobile App Purchase SDK

Use `mobileapp_purchase_sdk` to show store prices, start an in-app purchase, and restore purchases in an Android or iOS Flutter app. You build the UI. The plugin connects to Google Play Billing on Android and StoreKit 2 on iOS.

**Version `1.0.0-dev.58`**. See [production setup](#production-setup) for live store configuration and test environments. Native builds and live store behavior still need device verification. The [support matrix](doc/developer/SUPPORT.md) covers product types and platform limits.

[Security and encryption](#security-and-encryption) covers protected purchase data, device keys and storage failures.

## Initialize and validate the SDK source

Open the directory containing this package's root `pubspec.yaml` in your IDE.
The package name is `mobileapp_purchase_sdk`, regardless of the directory name or IDE
project label. Keep this package name consistent with imports and dependencies.
Use Flutter 3.44.0 or newer with Dart 3.12.0 or newer (below Dart 4.0).
Configure your IDE to use the same Flutter SDK as your terminal.

From the package root on macOS, Linux or Windows (PowerShell):

```sh
flutter --version
flutter pub get
cd example
flutter pub get
cd ..
flutter analyze
flutter test
cd example
flutter analyze
cd ..
```

On macOS or Linux, `bash tool/check_project.sh` runs the same checks and stops
on the first failure. Set `FLUTTER_BIN` to an absolute Flutter executable path
if necessary.

If the analyzer cannot resolve `package:flutter`, `package:crypto`,
`package:flutter_test` or `package:mobileapp_purchase_sdk`, first check that dependency
resolution succeeded in both directories. If switching from an older package
name or SDK, run `flutter clean` in both directories, repeat the commands above,
and restart the IDE's Dart analysis server. Do not copy `.dart_tool` from another
machine or change imports to conceal unresolved dependencies. Generated package
configuration is intentionally excluded from the distribution.

These checks validate Dart analysis and tests; they do not qualify native builds
or live store transactions.

## Try the example

Extract the plugin ZIP or open the package directory. With an Android device or iOS simulator selected, run the following commands from the project root.

```sh
cd example
flutter pub get
flutter run
```

Tap **Check connection**. If the app shows “Plugin connected. Purchases are not configured,” the native plugin answered. No store credentials or purchases are needed. See the [example source](example/lib/main.dart).

## Add the plugin to your app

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

The SDK targets Android API 24+ and iOS 15+. The examples use Flutter 3.47.7 and Dart 3.13.5. Check the [build settings](doc/developer/INTEGRATION.md#hosts) before running on a device.

## Check the connection

The Dart snippets below can live in the same file. Call the first function after Flutter initializes, for example from a button handler.

```dart
import 'package:mobileapp_purchase_sdk/mobileapp_purchase_sdk.dart';

Future<bool> pluginConnected() async {
  final status = await StorePurchases().scaffoldStatus();
  return status == ScaffoldStatus.notReady;
}
```

Here `notReady` means the native channel responded to the diagnostic. It says nothing about whether the user owns a product. If the check fails, verify the target and rebuild the native app.

## Configure the SDK

Suppose you sell lifetime access under the key `lifetime`. Configure the product in the store and bind the native account using the [Apple](doc/developer/INTEGRATION.md#apple-non-consumables) or [Google Play](doc/developer/INTEGRATION.md#play-non-consumables) setup instructions. Use the same product key, store ID and account context on both sides.

See the [configuration parameters](#configuration-parameters) for field descriptions, limits and an ad removal example.

Replace the sample product IDs and Play purchase option with your store values. Pass your app’s bundle ID or Android application ID as `appId`.

```dart
PurchaseSdkConfig lifetimeConfig(
  StoreProvider provider,
  String appId, {
  required StoreEnvironment environment,
}) {
  final apple = provider == StoreProvider.apple;
  final store = StoreAppScope(
    provider: provider,
    appId: appId,
    environment: environment,
  );
  return PurchaseSdkConfig(
    contractVersion: 1,
    revision: 1,
    applicationNamespace: 'example.app',
    context: PurchaseContext(store: store),
    storeScopes: [store],
    products: [
      ProductDefinition(
        key: 'lifetime',
        kind: ProductKind.nonConsumable,
        deliveryPolicy: DeliveryPolicy.sdkManaged,
        storeRefs: [
          StoreProductRef(
            store: store,
            sku: apple ? 'com.example.lifetime' : 'lifetime_sku',
            kind: ProductKind.nonConsumable,
            purchaseOptionId: apple ? null : 'buy',
          ),
        ],
        entitlementKeys: ['premium'],
      ),
    ],
    entitlements: [EntitlementDefinition(key: 'premium')],
    verificationMode: VerificationMode.local,
    offlinePolicy: OfflinePolicy.requireFresh,
    mappingMode: EntitlementMappingMode.optionalMappings,
    databasePolicy: DatabaseLocationPolicy.managedPrivate,
    evidencePolicy: EvidencePolicy.nativeProtected,
    retryPolicy: RetryPolicy(
      maxAttempts: 3,
      initialDelaySeconds: 10,
      maxDelaySeconds: 60,
    ),
    diagnosticsPolicy: DiagnosticsPolicy(
      maxRecords: 100,
      retentionSeconds: 86400,
    ),
  );
}
```

### Production setup

For live purchases on either store, pass **`StoreEnvironment.production`** to `lifetimeConfig` and set the matching native environment to **`"production"`**. The SDK accepts those settings. Neither platform has completed production qualification. Keep live checkout disabled until you have verified the release build and store flows on devices.

| Purchase environment | Dart value | Native value |
| --- | --- | --- |
| Live App Store or Google Play purchases | `StoreEnvironment.production` | `"production"` |
| TestFlight or Apple sandbox | `StoreEnvironment.test` | `"test"` |
| Local Xcode StoreKit testing | `StoreEnvironment.xcode` | `"xcode"` |
| Google Play license tester using test payment methods | `StoreEnvironment.test` | `"test"` |

The environment identifies the purchase records the SDK should use. The store controls billing. A release build can run in TestFlight, and a Play test track can charge real money. Choose the environment explicitly for the store and account you are using. See [Apple sandbox testing](https://developer.apple.com/documentation/storekit/testing-in-app-purchases-with-sandbox) and [Google Play license testing](https://developer.android.com/google/play/billing/test/setup).

#### Connect a live store

1. **Set the catalog.** Replace `example.app` with your stable application namespace. In `lifetimeConfig`, enter the actual App Store Connect and Play Console product IDs and the Play purchase option ID. Confirm the products are available for sale. Keep `lifetime` and `premium` consistent across Dart and the native catalog.
2. **Select the configuration for the installed app.** Replace the sample bundle ID or application ID below. Use only the function for the current platform.

```dart
PurchaseSdkConfig appStoreConfig() => lifetimeConfig(
  StoreProvider.apple,
  'com.example.reader',
  environment: StoreEnvironment.production,
);

PurchaseSdkConfig googlePlayConfig() => lifetimeConfig(
  StoreProvider.google,
  'com.example.reader',
  environment: StoreEnvironment.production,
);
```

3. **Bind the signed-in account in native code.** Pin the trusted production value of `config.installationHash`, including its prefix. Switching environments changes this hash. A test or Xcode hash will no longer match.

   - **iOS** — In [`bindApplePurchases`](doc/developer/INTEGRATION.md#apple-non-consumables), set `environment: "production"`. Supply the authenticated user’s stable account UUID, a fresh session handle, the active scene and the matching product and entitlement maps.
   - **Android** — In [`PlayPermanentAccount`](doc/developer/INTEGRATION.md#play-non-consumables), set `environment = "production"`. Supply the installed package name, its Play public verification key, the user’s stable obfuscated ID, a fresh session handle and the matching catalog. Implement `PlayPermanentHost` and recover pending acknowledgements at startup.

4. **Open the session.** With the helper below, call `await openStore(appStoreConfig(), handle)` on iOS or `await openStore(googlePlayConfig(), handle)` on Android. Pass the same opaque handle the native host bound. Refresh ownership with `appleRecovery()` or `playOwnership()`, then query the current price. Start checkout only after the user taps **Buy**.
5. **Verify the full flow before launch.** Test purchase, cancellation, pending approval, restart, restore, account switching and refunds. Confirm StoreKit finishes delivered transactions and Play acknowledges purchases. Grant access only after verifying ownership.

For a test run, use the same helper with the appropriate value from the table. For example, call `lifetimeConfig(StoreProvider.apple, 'com.example.reader', environment: StoreEnvironment.test)` for TestFlight. For a local StoreKit configuration in Xcode, pass `StoreEnvironment.xcode` and use `environment: "xcode"` in Swift. Google Play accepts only `test` and `production`.

### Configuration parameters

Three identifiers connect a store purchase to an app feature. The **product key** (`lifetime`) is what Dart queries and buys. The **SKU** identifies the item in a particular store. The **entitlement key** (`premium`) names the benefit the verified purchase grants. Both stores can sell the same benefit under different SKUs.

#### App and store

| Parameter | How to choose a value |
| --- | --- |
| `provider` | Pass `StoreProvider.apple` on iOS or `StoreProvider.google` on Android. The helper uses this argument to choose the SKU and purchase option. |
| `appId` | Pass the installed app’s iOS bundle identifier or Android application ID, including any test build suffix. The product ID goes in `sku`. |
| `environment` | Required. Use `StoreEnvironment.production` for live purchases on both platforms. For testing, choose `test` or `xcode` using the [environment table](#production-setup). Match the native host. |
| `contractVersion` | Keep `1`. This identifies the configuration format accepted by the SDK. |
| `revision` | Identifies this version of your configuration. Start at `1` and pass `session.config.revision` at checkout. Changing it changes the installation hash. |
| `applicationNamespace` | Replace `example.app` with a stable identifier for your app’s purchase configuration, such as `com.example.reader`. Keep it the same across logins. |
| `context` | `PurchaseContext(store: store)` selects the active store. The example binds the signed-in user in native code and passes the login’s opaque handle to `openStore`. |
| `storeScopes` | Lists the allowed combinations of provider, app ID and environment. Include the active store and every store used by a product reference, each once. For this helper, `[store]` is enough. |

**Keep Dart and native configuration in sync.** The trusted native host must pin the matching `config.installationHash`, including its prefix. The hash covers the revision, catalog and policies. An existing ledger can reject a changed mapping. Increasing `revision` alone does not update the native binding.

#### Products and benefits

| Parameter | How to choose a value |
| --- | --- |
| `products` | Add a `ProductDefinition` for each distinct item your app sells. A single product can have references for multiple stores. |
| `ProductDefinition.key` | Choose a unique, stable app key. Use it in `ProductQuery.productKeys`, `PurchaseRequest.productKey`, ownership checks and the native product map. |
| `ProductDefinition.kind` | Use `ProductKind.nonConsumable` for a one-time permanent unlock. Consumables and subscriptions require different delivery or renewal handling. |
| `deliveryPolicy` | `DeliveryPolicy.sdkManaged` lets the SDK record the mapped benefit after verification. It requires at least one entitlement key. Your app decides how to display the unlocked feature. |
| `storeRefs` | Supply at least one `StoreProductRef` linking the product to a store listing. Avoid duplicate or ambiguous references. |
| `StoreProductRef.store` | Use the matching entry from `storeScopes`. In the example this is the same `store` as the active context. |
| `StoreProductRef.sku` | Copy the exact product ID from App Store Connect or Play Console. Replace both sample IDs if you support both platforms. |
| `StoreProductRef.kind` | Describes the store listing. For this example, both `kind` fields must be `ProductKind.nonConsumable`. |
| `purchaseOptionId` | On Play, replace `buy` with the actual purchase option ID. Use a dedicated permanent SKU with one option. On Apple, omit this field or pass `null`. |
| `entitlements` and `EntitlementDefinition.key` | Declare each benefit once under a unique key, such as `premium`. Multiple products may grant the same benefit. |
| `entitlementKeys` | List the declared benefits this product grants. Use one named benefit for the Play permanent purchase path. Match the native mapping exactly. |

**Example — remove ads permanently.** Keep both kinds as `nonConsumable`. Set the product key to `remove_ads`, declare `EntitlementDefinition(key: 'ad_free')`, and set `entitlementKeys: ['ad_free']`. Enter the actual store IDs and Play option. Replace `'lifetime'` with `'remove_ads'` in the query, purchase, ownership check and native catalog. Use `ad_free` for the native benefit mapping. Hide ads only after verifying access.

For a consumable such as a coin pack, the constructor rejects `sdkManaged` and requires empty `entitlementKeys`. For a Play subscription, use `basePlanId` instead of `purchaseOptionId`. These flows need additional host integration. See [delivery policies](doc/developer/INTEGRATION.md#delivery-policies) and [subscriptions](doc/developer/INTEGRATION.md#subscriptions) before adapting the example.

#### Verification, offline access and storage

| Parameter | What it controls |
| --- | --- |
| `verificationMode` | Use `VerificationMode.local` for the SDK’s permanent checkout and omit `backendContractRef`. Play also needs the public verification key in native configuration. Server-backed and hybrid modes require a backend reference and are gated for this checkout. |
| `offlinePolicy` | `OfflinePolicy.requireFresh` requests current verification. If ownership cannot be refreshed, treat it as unresolved. `preserveVerifiedPerpetual` describes retaining previously verified permanent access. `boundedTerm` requires a positive `maxOfflineSeconds`, which must be omitted for other policies. Check support for the chosen flow before relying on offline access. |
| `mappingMode` | `EntitlementMappingMode.optionalMappings` allows products to reference benefits. SDK-managed products still need a mapping. `disabled` requires empty entitlement definitions and product mappings. |
| `databasePolicy` | Keep `DatabaseLocationPolicy.managedPrivate`. The plugin owns the private, encrypted ledger location. |
| `evidencePolicy` | Keep `EvidencePolicy.nativeProtected`. Native storage protects purchase proofs separately from the ledger. See [security and encryption](#security-and-encryption). |

#### Retry and diagnostic limits

These are positive whole numbers. The SDK validates them and includes them in the configuration hash. Native workers can use their own retry schedules, and the SDK does not enforce a general diagnostic cleanup schedule. Never retry a charge automatically because a response was lost.

| Parameter | Example | Meaning and valid range |
| --- | --- | --- |
| `retryPolicy.maxAttempts` | `3` | Attempt limit for retryable work, from 1 to 100. |
| `retryPolicy.initialDelaySeconds` | `10` | First retry delay in seconds, from 1 through `maxDelaySeconds`. |
| `retryPolicy.maxDelaySeconds` | `60` | Delay cap in seconds, at least the initial delay and at most 604,800 (7 days). |
| `diagnosticsPolicy.maxRecords` | `100` | Requested diagnostic record limit, from 1 to 100,000. This does not cap purchase history. |
| `diagnosticsPolicy.retentionSeconds` | `86400` | Requested diagnostic retention in seconds, from 1 to 31,536,000. The example requests one day. |

## Show a price

Open one session with the opaque handle supplied by your native account setup. Keep it open while the user browses and buys.

```dart
Future<PurchaseSession> openStore(PurchaseSdkConfig config, String handle) async {
  final PurchaseSession session = StorePurchases().session(config, contextId: handle);
  try {
    await session.initialize();
    return session;
  } catch (_) {
    await session.dispose();
    rethrow;
  }
}

Future<CatalogOffer?> lifetimeOffer(PurchaseSession session) async {
  final result = await session.queryProducts(
    ProductQuery(context: session.config.context, productKeys: ['lifetime']),
  );
  if (result.products.length != 1 || result.issues.isNotEmpty) return null;
  final offers = result.products.single.offers;
  if (offers.length != 1 || offers.single.pricingPhases.length != 1) return null;
  return offers.single;
}

String priceLabel(CatalogOffer offer) =>
    offer.pricingPhases.single.price.displayPrice;
```

This example expects one offer with one price. Show the store’s localized `priceLabel(offer)` on your Buy button. If the query returns `null`, keep the button disabled and let the user refresh.

## Start checkout

Call this only when the user taps **Buy**. Use the offer they selected in the same session. Generate and persist a unique operation ID for each intended purchase.

```dart
Future<CheckoutSnapshot> buyLifetime(
  PurchaseSession session,
  CatalogOffer offer,
  String operationId,
) {
  return session.purchase(
    PurchaseRequest(
      context: session.config.context,
      operationId: operationId,
      productKey: 'lifetime',
      product: offer.product,
      selectionFingerprint: offer.selectionFingerprint,
      quantity: 1,
      configRevision: session.config.revision,
    ),
  );
}
```

A pending or uncertain checkout does not unlock access. If a response is lost, check verified ownership before starting another purchase.

## Restore and recover

Use **Restore purchases** for an explicit user action. On startup or foreground return, read verified purchases without requesting an Apple sign-in prompt.

```dart
Future<void> restore(PurchaseSession session) => session.restorePurchases();

Future<bool> observedLifetime(PurchaseSession session) async {
  final apple = session.config.context.store.provider == StoreProvider.apple;
  final keys = apple
      ? (await session.appleRecovery()).productKeys
      : (await session.playOwnership()).productKeys;
  return keys.contains('lifetime');
}
```

A missing key alone does not prove a refund or revocation. Handle errors and partial results before changing access. Call `await session.dispose()` when the session ends.

## Security and encryption

The plugin automatically encrypts the local purchase ledger on Android and iOS. Your app needs no encryption settings, passwords or Dart keys. Storage keys stay in native code.

### What the plugin protects

| Purchase information | Protection at rest |
| --- | --- |
| Transaction IDs, purchase states, timestamps and verification results | Encrypted ledger snapshot |
| Entitlement grants, current access, subscription records and entitlement history | Encrypted ledger snapshot |
| Purchase history, pending checkouts, delivery records and recovery jobs | Encrypted ledger snapshot |
| Product catalog cache and other ledger rows | Encrypted ledger snapshot |
| Purchase proofs such as store tokens and signed transaction data | Separate native storage. The ledger holds references and digests. |

### How the ledger is encrypted

SQLite runs in memory, including its journal and temporary tables. After a write transaction changes the ledger, the plugin saves a complete encrypted snapshot.

1. **ML-KEM-768** encapsulates a fresh shared secret for the snapshot. This is the post-quantum part of the process.
2. **HKDF-SHA256** combines that secret with a separate 32-byte secret to derive the snapshot key.
3. **AES-256-GCM** encrypts the ledger with a fresh 96-bit nonce and a 128-bit authentication tag. The plugin verifies the tag before restoring any rows.
4. The plugin writes the encrypted snapshot to a temporary file, syncs it and atomically replaces `ledger.sqlite`. Despite its name, this file contains encrypted data. The plugin writes no plaintext SQLite database or journal to disk.

### Where keys and proofs are stored

| Platform | Ledger key protection | Purchase proofs |
| --- | --- | --- |
| Android | An **Android Keystore** AES-256-GCM key encrypts the ML-KEM seed and additional secret for each snapshot. The wrapped values accompany the snapshot in the app’s private no-backup directory. | A separate Keystore key protects proof files with AES-256-GCM. |
| iOS | The **iOS Keychain** stores the installation’s ML-KEM seed and additional secret in a device-only item. The ledger file is excluded from backup. | Proofs use separate device-only Keychain items. |

On iOS, these Keychain items are available after the first device unlock following a restart. They do not sync through iCloud.

### What your app should handle

- **Storage unavailable.** If a key is unavailable or authentication fails, the plugin blocks access and preserves the file. There is no plaintext fallback. If the device just restarted, retry after unlock. Do not delete the ledger or treat a storage error as a refund.
- **Purchase verification.** Encryption protects stored data. It cannot prevent deletion, replacement with an older valid snapshot or access from a compromised running app. Verify store ownership before granting access. Keep purchase data out of logs and protect any copies your app saves elsewhere.
- **Build and performance.** Android builds require the NDK and CMake 3.18 or newer. Keep the native sources in the plugin. Each write saves the entire ledger, so test memory use and write latency with your largest expected purchase history.

## Further reading

- [Integration guide](doc/developer/INTEGRATION.md) for account binding, verification and subscriptions
- [API reference](doc/developer/API.md) for methods, results and errors
## License

[MIT](LICENSE) · Copyright (c) 2026 Wickerblocks.

## Repository development

The Git repository includes the SDK, native platform sources, example, tests,
and developer documentation. GitHub Actions runs Dart analysis and tests on
pushes and pull requests using the minimum declared Flutter version. Native
builds and live store qualification are separate checks.
