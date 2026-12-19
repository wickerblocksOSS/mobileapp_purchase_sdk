import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

import 'wire_protocol.dart';
export 'wire_protocol.dart';

/// Provisional bootstrap interface. Domain values are in the core package;
/// operational protocol is deferred to PSDK-05 and later.
abstract class StorePurchasesPlatform {
  static StorePurchasesPlatform _instance = _UnsupportedPlatform();

  static StorePurchasesPlatform get instance => _instance;

  /// Called by the Flutter-generated Dart plugin registrant only.
  static void register(StorePurchasesPlatform implementation) {
    _instance = implementation;
  }

  Future<ScaffoldStatus> scaffoldStatus();

  Future<WireReply> send(WireRequest request) async =>
      WireReply.failure(request.requestId, WireFailure('unsupported'));

  Stream<WireEvent> events(String sessionId) =>
      Stream<WireEvent>.error(WireFailure('unsupported'));
}

class _UnsupportedPlatform extends StorePurchasesPlatform {
  @override
  Future<ScaffoldStatus> scaffoldStatus() async => ScaffoldStatus.unsupported;
}
