import 'package:flutter_test/flutter_test.dart';
import 'package:mobileapp_purchase_sdk/mobileapp_purchase_sdk.dart';
import 'package:mobileapp_purchase_sdk/src/platform_interface/mobileapp_purchase_sdk_platform_interface.dart';

class _NotReadyPlatform extends StorePurchasesPlatform {
  @override
  Future<ScaffoldStatus> scaffoldStatus() async => ScaffoldStatus.notReady;
}

void main() {
  test(
    'explicit injection delegates without changing global registration',
    () async {
      final original = StorePurchasesPlatform.instance;
      final sdk = StorePurchases(platform: _NotReadyPlatform());
      expect(await sdk.scaffoldStatus(), ScaffoldStatus.notReady);
      expect(StorePurchasesPlatform.instance, same(original));
    },
  );
}
