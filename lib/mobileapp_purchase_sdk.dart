export 'src/android/mobileapp_purchase_sdk_android.dart' show StorePurchasesAndroid;
export 'src/ios/mobileapp_purchase_sdk_ios.dart' show StorePurchasesIos;
import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';
import 'package:mobileapp_purchase_sdk/src/platform_interface/mobileapp_purchase_sdk_platform_interface.dart';

import 'package:mobileapp_purchase_sdk/src/platform_interface/lifecycle_client.dart';
import 'package:mobileapp_purchase_sdk/src/platform_interface/purchase_session.dart';

export 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';
export 'package:mobileapp_purchase_sdk/src/platform_interface/apple_catalog.dart';
export 'package:mobileapp_purchase_sdk/src/platform_interface/play_catalog.dart';
export 'package:mobileapp_purchase_sdk/src/platform_interface/lifecycle_client.dart'
    show LifecycleClient;

export 'package:mobileapp_purchase_sdk/src/platform_interface/purchase_session.dart';
export 'package:mobileapp_purchase_sdk/src/platform_interface/wire_protocol.dart'
    show WireFailure;

/// Headless limited preview. Account-scoped operations remain fail-closed.
final class StorePurchases {
  StorePurchases({StorePurchasesPlatform? platform}) : _platform = platform;

  final StorePurchasesPlatform? _platform;

  /// Development lifecycle only. Configuration is compared in memory, not persisted.
  LifecycleClient lifecycle(
    PurchaseSdkConfig config, {
    required String contextId,
  }) => LifecycleClient(
    _platform ?? StorePurchasesPlatform.instance,
    contextId: contextId,
    configHash: config.configHash,
    configuration: config,
    configuredProducts: config.products.expand((p) => p.storeRefs).toList(),
  );

  PurchaseSession session(
    PurchaseSdkConfig config, {
    required String contextId,
  }) => PurchaseSession(lifecycle(config, contextId: contextId), config);

  Future<ScaffoldStatus> scaffoldStatus() =>
      (_platform ?? StorePurchasesPlatform.instance).scaffoldStatus();
}
