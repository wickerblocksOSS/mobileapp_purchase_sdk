/// Development wire v1. Apple permanent operations require native authorization.
import 'dart:typed_data';

import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

const wireMethodsChannel = 'dev.storepurchases/v1/methods';
const wireEventsChannel = 'dev.storepurchases/v1/events';
const wireMajor = 1;
const wireMinor = 0;
const commandExtension = 'commandsV1';

bool validCommandHandshake(Object? value, {required bool requested}) =>
    value is List &&
    (value.isEmpty ||
        (requested && value.length == 1 && value.single == commandExtension));
const wireMaxInteger = 9007199254740991;
const wireMaxEpochMs = 253402300799999;
const wireReservedMethods = {
  'purchase',
  'initialize',
  'restorePurchases',
  'queryProducts',
  'queryPlayCapabilities',
  'reconcile',
  'confirmDelivery',
  'pendingDeliveries',
  'completePurchase',
  'resume',
  'closeSession',
  'queryPreviewCapabilities',
  'queryStorefrontCountry',
  'manageSubscriptions',
  'redeemOfferCode',
  'showBillingMessages',
  'queryOwnership',
  'queryEntitlement',
  'queryHistory',
  'ledgerSnapshot',
  'replayEvents',
  'refreshPurchases',
  'recoverPurchases',
  'rebuildEntitlements',
};

Never _bad() => throw const FormatException('Invalid purchase SDK wire data');

/// Copy and validate the entire graph, including ignored extension fields.
/// No floating-point, bytes, non-string map keys, or unbounded nesting.
Map<String, Object?> wireMap(Object? raw) {
  var nodes = 0;
  var units = 0;
  Object? copy(Object? v, int depth) {
    if (++nodes > 2048 || depth > 8) _bad();
    if (v == null || v is bool) return v;
    if (v is int && v >= -wireMaxInteger && v <= wireMaxInteger) return v;
    if (v is String) {
      // UTF-16 code units, identical to native String.length / utf16.count.
      units += v.length;
      if (v.length > 4096 || units > 65536) _bad();
      return v;
    }
    if (v is TypedData) _bad();
    if (v is List && v.length <= 128) {
      return List<Object?>.unmodifiable(v.map((x) => copy(x, depth + 1)));
    }
    if (v is Map && v.length <= 64) {
      final result = <String, Object?>{};
      for (final entry in v.entries) {
        final key = entry.key;
        if (key is! String || key.isEmpty || key.length > 128) _bad();
        copy(key, depth + 1);
        result[key] = copy(entry.value, depth + 1);
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    return _bad();
  }

  final value = copy(raw, 0);
  if (value is! Map<String, Object?>) _bad();
  return value;
}

String _id(Object? v) {
  if (v is! String ||
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').firstMatch(v)?.end !=
          v.length)
    _bad();
  return v;
}

int _integer(Object? v, [int max = wireMaxInteger]) {
  if (v is! int || v < 0 || v > max) _bad();
  return v;
}

Object? _required(Map<String, Object?> m, String key) {
  if (!m.containsKey(key)) _bad();
  return m[key];
}

final class WireRequest {
  WireRequest({
    required this.requestId,
    required this.method,
    this.operationId,
    this.contextId,
    this.sessionId,
    this.epoch,
    Map<String, Object?> payload = const {},
  }) : payload = wireMap(payload) {
    _id(requestId);
    _id(method);
    if (operationId != null) _id(operationId);
    if (contextId != null) _id(contextId);
    if (sessionId != null) _id(sessionId);
    if (epoch != null) _integer(epoch);
    if (wireReservedMethods.contains(method) &&
        (operationId == null ||
            contextId == null ||
            sessionId == null ||
            epoch == null))
      _bad();
    if ({'openSession', 'abandonSession'}.contains(method) &&
        (operationId == null ||
            contextId == null ||
            sessionId != null ||
            epoch != null))
      _bad();
    if (method == 'negotiate') {
      if (operationId != null ||
          contextId != null ||
          sessionId != null ||
          epoch != null)
        _bad();
      final min = _integer(this.payload['minMinor'], 65535);
      final max = _integer(this.payload['maxMinor'], 65535);
      if (min > max) _bad();
    }
  }
  final String requestId, method;
  final String? operationId, contextId, sessionId;
  final int? epoch;
  final Map<String, Object?> payload;
  factory WireRequest.fromMap(Object? raw) {
    final m = wireMap(raw);
    if (_integer(m['protocol']) != wireMajor) _bad();
    String? nullableId(String key) {
      final v = _required(m, key);
      return v == null ? null : _id(v);
    }

    final epoch = _required(m, 'epoch');
    return WireRequest(
      requestId: _id(m['requestId']),
      method: _id(m['method']),
      operationId: nullableId('operationId'),
      contextId: nullableId('contextId'),
      sessionId: nullableId('sessionId'),
      epoch: epoch == null ? null : _integer(epoch),
      payload: wireMap(m['payload']),
    );
  }
  Map<String, Object?> toMap() => wireMap({
    'protocol': wireMajor,
    'requestId': requestId,
    'method': method,
    'operationId': operationId,
    'contextId': contextId,
    'sessionId': sessionId,
    'epoch': epoch,
    'payload': payload,
  });
}

final class WireFailure implements Exception {
  WireFailure(
    this.code, {
    this.retryable = false,
    this.requiresUserAction = false,
    this.nativeCode,
  }) {
    _id(code);
  }
  final String code;
  final bool retryable, requiresUserAction;
  final int? nativeCode;
  SdkError toSdkError(String? operationId) => SdkError(
    code: SdkErrorCode.values.firstWhere(
      (e) => e.name == code,
      orElse: () => SdkErrorCode.unknown,
    ),
    reasonCode: code,
    retryable: retryable,
    operationId: operationId,
  );
  factory WireFailure.fromMap(Object? raw) {
    final m = wireMap(raw);
    final retry = m['retryable'];
    final action = m['requiresUserAction'];
    if (retry is! bool || action is! bool) _bad();
    final code = m['nativeCode'];
    if (code != null &&
        (code is! int || code < -2147483648 || code > 2147483647))
      _bad();
    return WireFailure(
      _id(m['code']),
      retryable: retry,
      requiresUserAction: action,
      nativeCode: code as int?,
    );
  }
  Map<String, Object?> toMap() => {
    'code': code,
    'retryable': retryable,
    'requiresUserAction': requiresUserAction,
    if (nativeCode != null) 'nativeCode': nativeCode,
  };
}

final class WireReply {
  WireReply.success(this.requestId, Map<String, Object?> payload)
    : payload = wireMap(payload),
      error = null {
    _id(requestId);
  }
  WireReply.failure(this.requestId, WireFailure failure)
    : payload = null,
      error = failure {
    _id(requestId);
  }
  final String requestId;
  final Map<String, Object?>? payload;
  final WireFailure? error;
  factory WireReply.fromMap(Object? raw, WireRequest request) {
    final m = wireMap(raw);
    if (_integer(m['protocol']) != wireMajor ||
        m['requestId'] != request.requestId)
      _bad();
    if (_required(m, 'revision') != null)
      _bad(); // No public ledger revision emitted yet.
    if (m['status'] == 'error' && !m.containsKey('payload')) {
      return WireReply.failure(
        request.requestId,
        WireFailure.fromMap(m['error']),
      );
    }
    if (m['status'] != 'ok' || m.containsKey('error')) _bad();
    final payload = wireMap(m['payload']);
    if (request.method == 'negotiate') {
      final minor = _integer(payload['minor'], 65535);
      if (_integer(payload['major']) != wireMajor ||
          minor != wireMinor ||
          minor < (request.payload['minMinor'] as int) ||
          minor > (request.payload['maxMinor'] as int) ||
          !{'ios', 'android'}.contains(payload['platform']) ||
          payload['ready'] != false ||
          !validCommandHandshake(
            payload['capabilities'],
            requested: request.payload['extension'] == commandExtension,
          ))
        _bad();
    } else if (request.method == 'diagnostic') {
      if (payload['ready'] != false) _bad();
    } else if ({
      'openSession',
      'initialize',
      'resume',
    }.contains(request.method)) {
      final session = _id(payload['sessionId']);
      final epoch = _integer(payload['epoch']);
      if (epoch == 0 ||
          payload['contextId'] != request.contextId ||
          payload['ready'] != false ||
          payload['readiness'] != 'blocked' ||
          (request.method != 'openSession' &&
              (session != request.sessionId || epoch != request.epoch)))
        _bad();
      if (payload.containsKey('storage')) {
        final storage = wireMap(payload['storage']);
        final state = storage['state'];
        final version = _required(storage, 'schemaVersion');
        final reason = _required(storage, 'reason');
        if (!{'uninitialized', 'ready', 'blocked'}.contains(state) ||
            (state == 'ready'
                ? (_integer(version) == 0 || reason != null)
                : version != null) ||
            (state == 'blocked'
                ? !{
                    'path',
                    'busy',
                    'full',
                    'corrupt',
                    'unsupportedSchema',
                    'io',
                    'migration',
                    'constraint',
                  }.contains(reason)
                : reason != null))
          _bad();
      }
    } else if ({'closeSession', 'abandonSession'}.contains(request.method)) {
      if (payload['closed'] != true) _bad();
    } else if (request.method == 'queryProducts') {
      final rows = request.payload['products'];
      final play =
          rows is List &&
          rows.isNotEmpty &&
          rows.first is Map &&
          ((rows.first as Map).containsKey('purchaseOptionId') ||
              (rows.first as Map).containsKey('basePlanId'));
      if ((play
              ? payload['responseCode'] != 0
              : !payload.containsKey('storefront')) ||
          payload['products'] is! List ||
          payload['issues'] is! List)
        _bad();
    } else if (request.method == 'queryPreviewCapabilities') {
      if (payload.length != 6 ||
          !{'ios', 'android'}.contains(payload['platform']) ||
          payload['catalogApi'] != true ||
          payload['purchaseReady'] != false ||
          payload['accountBound'] != false ||
          payload['durableEvents'] != false ||
          payload['deliveryEnabled'] != false)
        _bad();
    } else if ({
      'manageSubscriptions',
      'redeemOfferCode',
      'showBillingMessages',
    }.contains(request.method)) {
      if (payload.length != 1 || payload['refreshRequired'] is! bool) _bad();
    } else if (request.method == 'queryStorefrontCountry') {
      final country = payload['countryCode'];
      if (payload.length != 1 ||
          country is! String ||
          !RegExp(r'^[A-Z]{2,3}$').hasMatch(country))
        _bad();
    } else if (request.method == 'queryPlayCapabilities') {
      if (payload['features'] is! Map ||
          payload['verificationKeyConfigured'] is! bool)
        _bad();
    } else {
      validatePermanentResult(request, payload);
    }
    return WireReply.success(request.requestId, payload);
  }
}

/// Ephemeral transport event only; durable outbox and replay arrive later.
final class WireEvent {
  WireEvent._(
    this.sessionId,
    this.eventId,
    this.type,
    this.timestampMs,
    this.payload,
  );
  final String sessionId, eventId, type;
  final int timestampMs;
  final Map<String, Object?> payload;
  factory WireEvent.fromMap(Object? raw, String sessionId) {
    final m = wireMap(raw);
    if (_integer(m['protocol']) != wireMajor ||
        m['sessionId'] != sessionId ||
        _required(m, 'revision') != null ||
        _required(m, 'contextId') != null ||
        _required(m, 'operationId') != null ||
        _required(m, 'epoch') != null)
      _bad();
    final type = _id(m['type']);
    final payload = wireMap(m['payload']);
    if (type != 'transportReady' || payload['ready'] != false) _bad();
    return WireEvent._(
      _id(sessionId),
      _id(m['eventId']),
      type,
      _integer(m['timestampMs'], wireMaxEpochMs),
      payload,
    );
  }
  static Map<String, Object?> subscription(String sessionId) => {
    'protocol': wireMajor,
    'sessionId': _id(sessionId),
  };
}

WireFailure wireTransportFailure(
  WireRequest request, {
  required bool timedOut,
}) => WireFailure(
  request.method == 'purchase'
      ? 'submissionUnknown'
      : timedOut
      ? 'timeout'
      : 'transportUnavailable',
);

/// Validate direct platform implementations as well as method-channel responses.
void validatePermanentResult(WireRequest request, Map<String, Object?> value) {
  final play = request.payload['provider'] == 'google';
  if ((!play && request.payload['provider'] != 'apple') ||
      request.payload['intent'] !=
          (play ? 'playPermanentV1' : 'applePermanentV1') ||
      request.payload['mode'] != 'local' ||
      request.payload['extension'] != commandExtension ||
      request.operationId == null ||
      value['operationId'] != request.operationId ||
      value['sessionId'] != request.sessionId ||
      value['epoch'] != request.epoch ||
      value['contextId'] != request.contextId ||
      value['method'] != request.method ||
      _integer(value['ledgerRevision']) < 1)
    _bad();
  if (request.method == 'purchase') {
    if (play &&
        (value['alreadyOwned'] is! bool ||
            (value['alreadyOwned'] == true &&
                value['state'] != 'failedBeforeSubmission')))
      _bad();
    if (value.length != (play ? 10 : 9) ||
        request.payload['kind'] != 'nonConsumable' ||
        request.payload['quantity'] != 1 ||
        _integer(value['observedAtMs']) > 8640000000000000 ||
        !{
          'pending',
          'cancelledConfirmed',
          'failedBeforeSubmission',
          'submissionUnknown',
          'resolved',
        }.contains(value['state']))
      _bad();
    _id(value['attemptId']);
  } else {
    if (play) {
      if (_integer(value['pending']) > 128 ||
          _integer(value['awaitingAcknowledgement']) > 128)
        _bad();
    }
    if (!{
          'restorePurchases',
          'recoverPurchases',
          if (play) ...{'refreshPurchases', 'queryOwnership'},
        }.contains(request.method) ||
        value.length != (play ? 11 : 9) ||
        value['truncated'] is! bool ||
        value['productKeys'] is! List ||
        (value['productKeys'] as List).length > 128)
      _bad();
    _integer(value['rejected']);
    final keys = (value['productKeys'] as List).map(_id).toList();
    if (keys.toSet().length != keys.length) _bad();
  }
}
