# Public API reference (1.0.0-dev.58)

Import `package:mobileapp_purchase_sdk/mobileapp_purchase_sdk.dart`. This is a draft API; no stability or purchase-readiness promise. Internal native implementations and fixture tests are not public operational capability. Refer to `lib/` in each package for complete typed fields and validation.

Apple and Google permanent operations require the [native host setup](INTEGRATION.md). The general readiness flags remain false and do not probe a specific native binding.

| Entry point | Behavior now |
|---|---|
| `StorePurchases({platform})` | Optional explicit transport injection for tests; default registered platform |
| `scaffoldStatus()` | `notReady`, `unsupported`, or `transportUnavailable`; never ownership |
| `session(config, contextId: ...)` | Returns a headless `PurchaseSession` |
| `lifecycle(config, contextId: ...)` | Lower-level development `LifecycleClient`; not production API |
| `initialize()`, `resume()`, `dispose()` | Async lifecycle; initialize opens native storage; resume returns last readiness; dispose retires session |
| `capabilities()` | `PreviewCapabilities` API implementation states, unknown runtime eligibility |
| `subscriptions(host)` | Account-scoped offers, purchase and recovery. See [subscriptions](INTEGRATION.md#subscriptions). |
| `manageAppleSubscriptions()`, `redeemAppleOfferCode()` | Explicit native presentation. Refresh after dismissal. |
| `managePlaySubscription(product)` | Build the management URL for an active configured Play product. |
| `showPlayBillingMessages()` | Show transactional billing messages on a focused activity. True requests verification. |
| `acquisitions(host)` | Opt-in host adapter for checkout and per-transaction reconciliation. See [one-time acquisitions](INTEGRATION.md#one-time-acquisitions). |
| `backendEpoch`, `backendVerification(...)` | Active command epoch and scoped single-purchase verifier. Requires negotiated nonlocal mode and a trusted host. |
| `diagnostics()` | Redacted provider/storage state, reason and schema; no raw identifiers |
| `storefrontCountry()` | Transient Apple alpha-3 or Google alpha-2 country, not account identity |
| `queryProducts(ProductQuery, offerIds: ...)` | Read-only unified catalog, 1–8 configured keys, exactly one store ref per key and no duplicate SKU |
| `queryAppleCatalog(ProductQuery)` | Apple typed metadata; wrong platform rejected |
| `queryPlayCatalog(ProductQuery, offerIds: ...)` | Google typed metadata, explicit offer selection when required |
| `queryPlayCapabilities()` | Native feature-probe codes, not eligibility |
| `playSubscriptionManagementUri(StoreProductRef)` | Pure URI builder for configured Google subscription with base plan; host chooses whether to open |

`PreviewStatus.purchaseReady`, `PreviewCapabilities.purchaseReady`, `accountBound`, `durableEvents`, `deliveryEnabled` are false. `apiState(PreviewFeature)` reports `exposed`, `gated`, `unsupported`, or `notImplemented`; availability of an API is not availability of a product or program. Catalog results include `products`, `issues`, `missing`, `unfetched`, `observedAt`. A missing item is not an ownership denial. Display localized `Money.displayPrice`; never derive prices from IDs or convert exact decimals to floating-point for billing. Refresh metadata instead of reusing stale selection IDs. Apple/Google catalog types carry platform-specific terms and capability fields; metadata does not guarantee eligibility or support for purchase execution.

### Play catalog batching and rental durations

Use separate requests for one-time items (including rentals) and subscriptions (including prepaid and installment plans). Both session catalog methods reject a mixed Play batch with `WireFailure('invalidRequest')` before sending a product query. The eight-key limit applies to each batch.

For a Play rental, `CatalogOffer.rentalTerms` preserves `rentalPeriod` and the optional `rentalExpirationPeriod` exactly as returned by the typed catalog. For example, P30D and PT48H remain separate durations. The optional key is omitted from JSON when absent. No playback duration or absolute expiry date is inferred.

## Account changes and command capabilities

After initialization, inspect `(await session.capabilities()).accountSwitching`. If true, clear the old account view and replace the session with the returned, already initialized handle.

```dart
session = await session.switchAccount(
  AccountContext(subjectRef: opaqueSubject),
  contextId: freshOpaqueContextId,
);
```

Pass null for the account to return to guest scope. Generate a fresh opaque context ID each time. Keep account identifiers out of it. The old handle retires before replacement. On failure keep the old view cleared and reinitialize explicitly. Do not replay old account requests in the new scope. Other handles remain independent.

`typedCommands` reports negotiated validation. Use `supportsCommand(PreviewFeature.purchase, kind: ProductKind.nonConsumable)`, `supportsHistorySource`, `supportsCompletion` and `verificationMode` to check request shapes. These checks confer no entitlement or store eligibility. For old peers switching returns unsupported and gated calls keep empty payloads.

The native installation pin excludes the account only when both peers negotiate commandsV1. The full Dart configHash remains account-specific. Do not mix incompatible legacy account pins and extended pins in one process. Repeat a caller-assigned operation ID only with identical input. Native validation holds at most 128 distinct checkout, confirmation or settlement attempts per session. A changed request or full table yields operationConflict. This protection ends on retirement and never triggers automatic retries.

## Operational methods

| Method | Contract intent |
|---|---|
| `purchase(PurchaseRequest)` | Apple or Google local SDK-managed non-consumable, quantity one. Returns a CheckoutSnapshot. Other paths remain gated. |
| `queryEntitlement(key)` | General entitlement lookup remains gated |
| `playOwnership()`, `queryOwnership(product)` | Fresh Play ownership for the configured allowlist or one non-consumable. Returns PlayOwnershipSnapshot. |
| `refresh()` | Play ownership refresh without a report |
| `history(HistoryQuery)` | Scoped history; Google store-visible history unsupported, local history gated |
| `ledgerSnapshot()`, `replay(cursor, limit: ...)`, `events(cursor, limit: ...)` | Snapshot and committed replay; not operational; replay limit 1–32 |
| `restorePurchases()`, `recover()` | Apple restore requests explicit sync. Apple recovery reads without prompting. Both Play calls perform an ownership refresh. |
| `appleRecovery(synchronize: false)` | AppleRecoverySnapshot with productKeys, revision, rejected and truncated. Pass true only on a Restore button tap. |
| `reconcile()`, `rebuild()` | Gated |
| `pendingDeliveries(limit: ...)`, `confirmDelivery(DeliveryConfirmation)`, `completePurchase(CompletionRequest)` | Durable delivery then settlement; gated; pending limit 1–100 |

A resolved checkout identifies a verified transaction. Settlement is a separate durable job. Pending and submissionUnknown convey no ownership. A transport timeout can follow submission. Use silent recovery before any new attempt. Catch `WireFailure` and inspect `code`, `retryable`, `requiresUserAction` without logging raw inputs or native codes. `SdkError` is a redacted value contract. A blocked/unknown result is not an entitlement revocation. Never auto-retry a mutation or treat a fake success as store proof.

## Core contracts

`PurchaseSdkConfig` pins a revision and canonical comparison hash (not authentication); `StoreAppScope`, `PurchaseContext`, `AccountContext` and `StoreProductRef` separate app, provider, environment and opaque host identity. `ProductDefinition`, `EntitlementDefinition`, `DeliveryPolicy`, `EntitlementMappingMode` describe intended products and benefits. `PurchaseRequest`, `CheckoutSnapshot`, `TransactionSnapshot`, `EntitlementSnapshot`, `DeliveryRecord`, `CompletionRequest`, `HistoryQuery` and replay models are immutable draft data; construction does not execute anything. `VerificationTransport`, `BackendScope`, `BackendRequest`, `BackendEvidenceRef`, `BackendFence` and external billing contracts are independent proposed transport/policy models, not a network client or native integration. See full source `schema/backend/PROTOCOL_V1.md` for details.

## External billing rehearsal

The core library provides ExternalAttemptBinding.recheck, namespace and binding
for correlation. planExternalReport returns a stable report key and a proposed
action for a verified historical attempt. Neither function performs I/O.
Use the original enabled configuration for historical obligations. Only a
successful atomic reservation permits a simulated write. Digest equality
does not authenticate an observation.
