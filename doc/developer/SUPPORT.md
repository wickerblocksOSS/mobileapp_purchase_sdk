# Compatibility, capability and dependency inventory

Version 1.0.0-dev.58. No mobile platform is production-qualified. Use the V1 [qualification report](../../README.md) for release status. Older checkpoints are historical. The public surface is narrower than internal implementation.

## V1 build matrix

| Component | V1 target | Validation scope |
|---|---|---|
| SDK packages | 1.0.0-dev.58 | One Flutter plugin package |
| Flutter and Dart | Flutter 3.44.0 or later, Dart 3.12 to below 4 | Host checks use Flutter 3.47.7 and Dart 3.13.5. Minimum versions unverified |
| Android | API 24 minimum, compile/target 36, Java 17, AGP 9.2.1, Gradle 9.4.1, built-in Kotlin | Android-only and dual project generation, registrants and debug kernel. APK and Play track open |
| iOS | iOS 15 minimum, StoreKit 2, SwiftPM or CocoaPods | iOS-only and dual project generation, registrants and debug kernel. Xcode builds and sandbox open |
| Other Flutter targets | Unsupported | No desktop or web implementation |

## V1 capabilities

| Capability | Apple | Google |
|---|---|---|
| Read-only catalog/prices, diagnostics, country | Exposed | Exposed |
| Play feature probe / subscription management URI | Not applicable | Exposed |
| Single non-consumable checkout, pending approval and restore | Native opt-in integration, SDK-managed delivery only | Native opt-in integration with signed ownership refresh and WorkManager acknowledgement |
| Consumable delivery | Host adapter, cumulative receipts, guarded finish | Host adapter, signed single SKU, guarded consume |
| Multiple quantities and rentals | 1–10 units, app-defined fixed term | Verified quantity, authoritative rental interval |
| Multi-product bundles | Unsupported | Host-supplied authoritative lines, up to eight same-kind products |
| Auto-renewing subscriptions and replacements | Host adapter, verified StoreKit status or backend | Host adapter, verified backend required |
| Non-renewing subscriptions | Verified transaction and configured fixed duration | Unsupported |
| Prepaid and installment | Unsupported | Backend-confirmed top-ups and commitment status |
| Introductory and promotional offers | Host checkout, promotional authorization required | Host checkout, eligible exact plan and offer |
| Win-back offers | Eligible Apple subscriptions with native offer support | Unsupported as an Apple offer type |
| Family Sharing | Fresh recipient-bound non-consumables only | Unsupported |
| Preorders | Unsupported | Host-confirmed permanent product after release, no local-only path |
| Outside-app acquisitions | Verified account or recipient binding | Verified account binding |
| Refunds, partial adjustments, reversal, revocation | Verified cumulative host facts | Verified cumulative host facts |
| Ownership, delivery, entitlement, history/replay | Internal/contract, gated | Internal/contract, gated |
| Store-visible historical scan | Internal bounded scan, gated | Unsupported |
| Management and redemption | Native management and offer-code sheets with bound scene | Configured management URL, external redemption through status recovery |
| Billing messages | System-managed, no custom presentation | Native transactional message, refresh signal only |
| Backend verification and hybrid reconciliation | Host-supplied verification and status reads | Host-supplied verification and status reads |
| Alternative billing | Not implemented public API | Not implemented public API |

Regional, OS, store version, account, product, eligibility, signing and approval constraints apply. Do not launch an external payment flow or infer program eligibility: D08 is unresolved, real provider reporting and payment integration do not exist. D04/D05/D06/D09/D10/D11/D12 and prior acceptance gates remain unresolved as documented in the original plan. Consult current storefront agreements before any real integration.

## Direct dependency notices (declared, not a resolved SBOM)

| Dependency | Declared version / origin | Role |
|---|---|---|
| Flutter and flutter_test / integration_test | Flutter SDK >=3.44.0 candidate | Plugin bridge and tests |
| Dart | >=3.12.0 <4.0.0 | Core and facade |
| crypto | ^3.0.6 | Config comparison SHA-256, not DB encryption |
| Apple StoreKit 2, Security, Foundation and system sqlite3 | iOS system frameworks | Native storefront/evidence/storage |
| Android framework SQLite/Keystore | Android API 24+ | Native evidence/storage |
| Google Play Billing | 9.1.0 | Native Android store |
| AndroidX WorkManager | 2.10.5 | Background recovery |

No third-party dependency binaries are bundled. Third-party software retains its own licensing terms; resolve exact versions and collect their license notices from actual dependency artifacts before distribution. Google Billing is subject to its applicable SDK terms; system frameworks are subject to platform terms. The SDK is licensed under MIT. A transitive SBOM, license clearance, security audit, actual mobile dependency resolution and public package metadata are still required. No SQLCipher, Pigeon, StoreKit 1 or official Flutter purchase plugin runtime dependency.

## Integrated qualification checkpoint

See [qualification](../../README.md) for release requirements. Host-only tests cannot qualify a release or override the open approval decisions.
