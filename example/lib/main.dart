import 'package:flutter/material.dart';
import 'package:mobileapp_purchase_sdk/mobileapp_purchase_sdk.dart';

void main() => runApp(const MaterialApp(home: PurchaseExample()));

class PurchaseExample extends StatefulWidget {
  const PurchaseExample({super.key});

  @override
  State<PurchaseExample> createState() => _PurchaseExampleState();
}

class _PurchaseExampleState extends State<PurchaseExample> {
  final purchases = StorePurchases();
  String? message = 'Check that Flutter can reach the native plugin.';

  Future<void> checkConnection() async {
    setState(() => message = null);
    final status = await purchases.scaffoldStatus();
    if (!mounted) return;
    setState(() {
      message = switch (status) {
        ScaffoldStatus.notReady =>
          'Plugin connected. Purchases are not configured.',
        ScaffoldStatus.unsupported => 'Open this example on Android or iOS.',
        ScaffoldStatus.transportUnavailable =>
          'Plugin unavailable. Rebuild the app and try again.',
      };
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Mobile App Purchase SDK',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              Text(message ?? 'Checking…', textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: message == null ? null : checkConnection,
                child: const Text('Check connection'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
