export 'src/domain_models.dart';
export 'src/event_replay.dart';
export 'src/backend_contract.dart';
export 'src/external_billing_contract.dart';

/// Draft diagnostic result, not an entitlement or storefront capability.
enum ScaffoldStatus { notReady, unsupported, transportUnavailable }
