import 'dart:async';

import 'package:flutter/services.dart';
import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';
import 'package:mobileapp_purchase_sdk/src/platform_interface/mobileapp_purchase_sdk_platform_interface.dart';

/// Native registration and opt-in Play operations.
final class StorePurchasesAndroid extends StorePurchasesPlatform {
  StorePurchasesAndroid({
    Duration requestTimeout = const Duration(seconds: 25),
    this.storeTimeout = const Duration(minutes: 5),
  }) : _requestTimeout = requestTimeout {
    if (storeTimeout <= Duration.zero)
      throw ArgumentError('Invalid store timeout');
    if (requestTimeout <= Duration.zero) throw ArgumentError('Invalid timeout');
  }
  final Duration _requestTimeout;
  final Duration storeTimeout;
  static void registerWith() {
    StorePurchasesPlatform.register(StorePurchasesAndroid());
  }

  static const _channel = MethodChannel('dev.storepurchases/android/scaffold');

  @override
  Future<ScaffoldStatus> scaffoldStatus() async {
    try {
      final status = await _channel.invokeMethod<String>('scaffoldStatus');
      return status == 'not_ready'
          ? ScaffoldStatus.notReady
          : ScaffoldStatus.transportUnavailable;
    } on MissingPluginException {
      return ScaffoldStatus.transportUnavailable;
    } on PlatformException {
      return ScaffoldStatus.transportUnavailable;
    } on TypeError {
      return ScaffoldStatus.transportUnavailable;
    }
  }

  static const _methods = MethodChannel(wireMethodsChannel);
  static const _events = EventChannel(wireEventsChannel);

  @override
  Future<WireReply> send(WireRequest request) async {
    final Map<String, Object?> envelope;
    try {
      envelope = request.toMap();
    } on FormatException {
      return WireReply.failure(
        request.requestId,
        WireFailure('invalidRequest'),
      );
    }
    try {
      final raw = await _methods
          .invokeMethod<Object?>('request', envelope)
          .timeout(
            request.payload['intent'] == 'playPermanentV1'
                ? storeTimeout
                : _requestTimeout,
          );
      final reply = WireReply.fromMap(raw, request);
      if (request.method == 'negotiate' &&
          reply.payload != null &&
          reply.payload!['platform'] != 'android') {
        return WireReply.failure(
          request.requestId,
          WireFailure('transportUnavailable'),
        );
      }
      return reply;
    } on TimeoutException {
      return WireReply.failure(
        request.requestId,
        wireTransportFailure(request, timedOut: true),
      );
    } on MissingPluginException {
      return WireReply.failure(
        request.requestId,
        wireTransportFailure(request, timedOut: false),
      );
    } on PlatformException catch (error) {
      if (error.code == 'unsupported_protocol') {
        return WireReply.failure(request.requestId, WireFailure('unsupported'));
      }
      if (error.code == 'invalid_arguments') {
        return WireReply.failure(
          request.requestId,
          WireFailure('invalidRequest'),
        );
      }
      return WireReply.failure(
        request.requestId,
        wireTransportFailure(request, timedOut: false),
      );
    } on FormatException {
      return WireReply.failure(
        request.requestId,
        wireTransportFailure(request, timedOut: false),
      );
    } on TypeError {
      return WireReply.failure(
        request.requestId,
        wireTransportFailure(request, timedOut: false),
      );
    }
  }

  @override
  Stream<WireEvent> events(String sessionId) async* {
    try {
      await for (final raw in _events.receiveBroadcastStream(
        WireEvent.subscription(sessionId),
      )) {
        yield WireEvent.fromMap(raw, sessionId);
      }
    } on PlatformException {
      throw WireFailure('transportUnavailable');
    } on MissingPluginException {
      throw WireFailure('transportUnavailable');
    } on FormatException {
      throw WireFailure('transportUnavailable');
    }
  }
}
