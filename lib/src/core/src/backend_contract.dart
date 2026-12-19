import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'domain_models.dart';

part 'permanent_verification.dart';

/// Draft PSDK-33 contract only. Not connected to native settlement or grants.
enum BackendOperation {
  submitEvidence,
  fetchTransactionStatus,
  fetchEntitlementSnapshot,
  reconcileHistory,
  confirmDelivery,
  fetchDeliveryStatus,
  fetchCompletionStatus,
  submitAdjustment,
  fetchAdjustmentStatus,
  offerAuthorization,
  externalBillingReportStatus,
}

enum BackendDecision { accepted, rejected, unknown, retry }

enum BackendCompletionOwner { none, native, server }

enum BackendCheck {
  accepted,
  rejected,
  unknown,
  retry,
  replay,
  stale,
  invalid,
  unavailable,
}

Never _bad() => throw const FormatException('Invalid backend contract');
String _ref(Object? v) {
  if (v is! String ||
      !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$').hasMatch(v))
    _bad();
  return v;
}

int _num(Object? v, {int min = 0, int max = maxSafeRevision}) {
  if (v is! int || v < min || v > max) _bad();
  return v;
}

String _hash(Object? v) {
  if (v is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(v)) _bad();
  return v;
}

JsonMap _object(Object? v) {
  if (v is! Map<String, Object?>) _bad();
  return v;
}

void _exact(JsonMap m, Set<String> keys) {
  if (m.length != keys.length || !m.keys.every(keys.contains)) _bad();
}

T _named<T extends Enum>(Object? v, List<T> values) {
  for (final x in values) {
    if (x.name == v) return x;
  }
  _bad();
}

Object? _ordered(Object? v) {
  if (v is Map<String, Object?>) {
    final keys = v.keys.toList()..sort();
    return {for (final k in keys) k: _ordered(v[k])};
  }
  if (v is List<Object?>) return v.map(_ordered).toList();
  return v;
}

String _digest(JsonMap v) =>
    sha256.convert(utf8.encode(jsonEncode(_ordered(v)))).toString();

/// Non-secret identifiers only. Session reference is a binding ID, not a bearer credential.
final class BackendScope {
  BackendScope.fromJson(JsonMap json)
    : _json = Map<String, Object?>.unmodifiable(json) {
    _exact(_json, {
      'backendRef',
      'subjectRef',
      'sessionRef',
      'provider',
      'appId',
      'environment',
      'configHash',
      'accountEpoch',
    });
    for (final k in ['backendRef', 'subjectRef', 'sessionRef', 'appId']) {
      _ref(_json[k]);
    }
    if (!['apple', 'google'].contains(_json['provider']) ||
        !['production', 'test', 'xcode'].contains(_json['environment']) ||
        (_json['environment'] == 'xcode' && _json['provider'] != 'apple'))
      _bad();
    if (_json['configHash'] is! String ||
        !RegExp(
          r'^psdk-config-v1:[a-f0-9]{64}$',
        ).hasMatch(_json['configHash'] as String))
      _bad();
    _num(_json['accountEpoch']);
  }
  final JsonMap _json;
  JsonMap toJson() => Map<String, Object?>.of(_json);
  String get bindingDigest => _digest(_json);

  /// Revision stream survives session, epoch and configuration changes.
  String get streamDigest => _digest({
    for (final k in [
      'backendRef',
      'subjectRef',
      'provider',
      'appId',
      'environment',
    ])
      k: _json[k],
  });
  @override
  String toString() => 'BackendScope(<redacted>)';
}

final class BackendRequest {
  BackendRequest({
    required this.scope,
    required this.operation,
    required this.requestId,
    required this.idempotencyKey,
    required this.payloadDigest,
    this.targetRef,
    this.cursor,
  }) {
    _ref(requestId);
    _ref(idempotencyKey);
    _hash(payloadDigest);
    if (targetRef != null) _ref(targetRef);
    if (cursor != null) _ref(cursor);
    final scoped =
        operation != BackendOperation.fetchEntitlementSnapshot &&
        operation != BackendOperation.reconcileHistory;
    if (scoped != (targetRef != null) ||
        (cursor != null && operation != BackendOperation.reconcileHistory))
      _bad();
  }
  final BackendScope scope;
  final BackendOperation operation;
  final String requestId, idempotencyKey, payloadDigest;
  final String? targetRef, cursor;
  JsonMap toJson() => {
    'version': 1,
    'scope': scope.toJson(),
    'operation': operation.name,
    'requestId': requestId,
    'idempotencyKey': idempotencyKey,
    'payloadDigest': payloadDigest,
    'targetRef': targetRef,
    'cursor': cursor,
  };
  String get requestDigest => _digest(toJson());
  @override
  String toString() => 'BackendRequest(<redacted>)';
}

/// Native evidence locator only; not a receipt, token or authorization to read one.
final class BackendEvidenceRef {
  BackendEvidenceRef(this.value) {
    _ref(value);
  }
  final String value;
  @override
  String toString() => 'BackendEvidenceRef(<redacted>)';
}

/// The host authenticates the connection and checks its current session itself.
/// No response-supplied boolean can establish authentication. An implementation
/// must not log request/evidence/response contents. No implementation is bundled.
abstract interface class VerificationTransport {
  bool isAuthenticated(BackendScope scope, {required bool background});
  Future<JsonMap> exchange(BackendRequest request);
  Future<JsonMap> submitEvidence(
    BackendRequest request,
    BackendEvidenceRef evidence,
  );
}

/// Operation-specific accepted payloads. No raw evidence or credentials accepted.
void _fact(JsonMap item) {
  _exact(item, {
    'itemRef',
    'sku',
    'quantity',
    'refundedQuantity',
    'state',
    'validFromMs',
    'validUntilMs',
  });
  _ref(item['itemRef']);
  _ref(item['sku']);
  final q = _num(item['quantity'], min: 1, max: maxPurchaseQuantity);
  _num(item['refundedQuantity'], max: q);
  if (![
    'pending',
    'purchased',
    'revoked',
    'refunded',
    'expired',
    'unknown',
  ].contains(item['state']))
    _bad();
  _interval(item);
}

void _interval(JsonMap item) {
  final start = item['validFromMs'];
  final end = item['validUntilMs'];
  if (start != null) _num(start);
  if (end != null) {
    if (start == null || _num(end) <= _num(start)) _bad();
  }
}

void _records(Object? value, String key, void Function(JsonMap) check) {
  if (value is! List<Object?> || value.length > 100) _bad();
  final seen = <String>{};
  for (final v in value) {
    final item = _object(v);
    check(item);
    if (!seen.add(_ref(item[key]))) _bad();
  }
}

void _coverage(Object? v) {
  if (!['partial', 'complete', 'unknown'].contains(v)) _bad();
}

void _accepted(BackendOperation operation, JsonMap p, String? target) {
  switch (operation) {
    case BackendOperation.submitEvidence:
    case BackendOperation.fetchTransactionStatus:
      _exact(p, {
        'transactionRef',
        'items',
        'completionOwner',
        'lifecycleVersion',
      });
      if (_ref(p['transactionRef']) != target) _bad();
      _num(p['lifecycleVersion'], min: 1);
      _records(p['items'], 'itemRef', _fact);
      if ((p['items'] as List<Object?>).isEmpty) _bad();
      _named(p['completionOwner'], BackendCompletionOwner.values);
      break;
    case BackendOperation.fetchEntitlementSnapshot:
      _exact(p, {'coverage', 'entitlements'});
      _coverage(p['coverage']);
      _records(p['entitlements'], 'key', (item) {
        _exact(item, {'key', 'state', 'validFromMs', 'validUntilMs'});
        if (![
          'active',
          'grace',
          'expired',
          'revoked',
          'suspended',
          'unknown',
        ].contains(item['state']))
          _bad();
        _interval(item);
        if (['active', 'grace'].contains(item['state']) &&
            item['validFromMs'] == null)
          _bad();
      });
      break;
    case BackendOperation.reconcileHistory:
      _exact(p, {'coverage', 'snapshotRef', 'nextCursor', 'transactions'});
      _coverage(p['coverage']);
      _ref(p['snapshotRef']);
      if (p['nextCursor'] != null) _ref(p['nextCursor']);
      _records(p['transactions'], 'transactionRef', (item) {
        _accepted(
          BackendOperation.fetchTransactionStatus,
          item,
          _ref(item['transactionRef']),
        );
      });
      break;
    case BackendOperation.confirmDelivery:
    case BackendOperation.fetchDeliveryStatus:
    case BackendOperation.submitAdjustment:
    case BackendOperation.fetchAdjustmentStatus:
      _exact(p, {'targetRef', 'receiptRef', 'quantity', 'state'});
      if (_ref(p['targetRef']) != target) _bad();
      _ref(p['receiptRef']);
      final adjustment =
          operation == BackendOperation.submitAdjustment ||
          operation == BackendOperation.fetchAdjustmentStatus;
      final quantity = _num(
        p['quantity'],
        min: adjustment ? -maxPurchaseQuantity : 1,
        max: maxPurchaseQuantity,
      );
      if (quantity == 0 ||
          !['pending', 'confirmed', 'rejected'].contains(p['state']))
        _bad();
      break;
    case BackendOperation.fetchCompletionStatus:
      _exact(p, {'targetRef', 'owner', 'action', 'state', 'deadlineMs'});
      if (_ref(p['targetRef']) != target) _bad();
      _named(p['owner'], BackendCompletionOwner.values);
      if (!['finish', 'acknowledge', 'consume'].contains(p['action']) ||
          !['ready', 'uncertain', 'completed', 'blocked'].contains(p['state']))
        _bad();
      if (p['deadlineMs'] != null) _num(p['deadlineMs']);
      break;
    case BackendOperation.offerAuthorization:
      _exact(p, {'targetRef', 'authorizationRef', 'offerDigest'});
      if (_ref(p['targetRef']) != target) _bad();
      _ref(p['authorizationRef']);
      _hash(p['offerDigest']);
      break;
    case BackendOperation.externalBillingReportStatus:
      _exact(p, {'targetRef', 'receiptRef', 'state'});
      if (_ref(p['targetRef']) != target) _bad();
      _ref(p['receiptRef']);
      if (!['pending', 'confirmed', 'rejected'].contains(p['state'])) _bad();
      break;
  }
}

/// Structural acceptance only. Even accepted replies cannot apply an entitlement.
final class BackendFence {
  BackendFence({
    required this.streamDigest,
    int priorVersion = 0,
    String? priorDigest,
  }) : _version = priorVersion,
       _lastDigest = priorDigest {
    _hash(streamDigest);
    _num(priorVersion);
    if (priorDigest != null) _hash(priorDigest);
    if ((priorVersion == 0) != (priorDigest == null)) _bad();
  }
  final String streamDigest;
  int _version;
  String? _lastDigest;
  bool _busy = false;
  JsonMap? _validated;
  bool _timedOut = false;
  int get version => _version;
  String? get responseDigest => _lastDigest;

  /// Must run inside a single authoritative session. Production needs durable CAS
  /// of the watermark and atomic projection, not this in-memory reference fence.
  Future<BackendCheck> check({
    required BackendRequest request,
    required VerificationTransport transport,
    required int Function() trustedNowMs,
    BackendEvidenceRef? evidence,
    bool background = false,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (_busy ||
        request.scope.streamDigest != streamDigest ||
        (request.operation == BackendOperation.submitEvidence) !=
            (evidence != null) ||
        timeout <= Duration.zero ||
        timeout > const Duration(seconds: 60))
      return BackendCheck.invalid;
    _busy = true;
    _validated = null;
    _timedOut = false;
    try {
      if (!transport.isAuthenticated(request.scope, background: background))
        return BackendCheck.unavailable;
      final reply =
          await (evidence == null
                  ? transport.exchange(request)
                  : transport.submitEvidence(request, evidence))
              .timeout(timeout);
      if (!transport.isAuthenticated(request.scope, background: background))
        return BackendCheck.unavailable;
      return _checkReply(
        request,
        _object(jsonDecode(jsonEncode(reply))),
        trustedNowMs(),
      );
    } on TimeoutException {
      _timedOut = true;
      return BackendCheck.unavailable;
    } on FormatException {
      return BackendCheck.invalid;
    } catch (_) {
      return BackendCheck.unavailable;
    } finally {
      _busy = false;
    }
  }

  BackendCheck _checkReply(BackendRequest request, JsonMap r, int now) {
    _exact(r, {
      'version',
      'requestDigest',
      'scope',
      'operation',
      'idempotencyKey',
      'serverVersion',
      'issuedAtMs',
      'expiresAtMs',
      'decision',
      'retryAfterMs',
      'payload',
    });
    if (_num(r['version']) != 1 ||
        r['requestDigest'] != request.requestDigest ||
        BackendScope.fromJson(_object(r['scope'])).bindingDigest !=
            request.scope.bindingDigest ||
        r['operation'] != request.operation.name ||
        r['idempotencyKey'] != request.idempotencyKey)
      _bad();
    final version = _num(r['serverVersion'], min: 1);
    final issued = _num(r['issuedAtMs']);
    final expiry = _num(r['expiresAtMs']);
    _num(now);
    if (issued > now || expiry <= now || expiry <= issued)
      return BackendCheck.stale;
    final decision = _named(r['decision'], BackendDecision.values);
    if (decision == BackendDecision.accepted) {
      final payload = _object(r['payload']);
      _accepted(request.operation, payload, request.targetRef);
      if (request.operation == BackendOperation.offerAuthorization &&
          payload['offerDigest'] != request.payloadDigest)
        _bad();
      if (r['retryAfterMs'] != null) _bad();
    } else {
      if (r['payload'] != null) _bad();
      if (decision == BackendDecision.retry) {
        _num(r['retryAfterMs'], min: 1, max: 86400000);
      } else if (r['retryAfterMs'] != null) {
        _bad();
      }
    }
    final digest = _digest(r);
    if (version < _version) return BackendCheck.stale;
    if (version == _version)
      return digest == _lastDigest ? BackendCheck.replay : BackendCheck.invalid;
    _version = version;
    _lastDigest = digest;
    _validated = r;
    return BackendCheck.values.byName(decision.name);
  }
}

/// Draft transition preflight, not an approval or activation API.
bool backendModeTransitionEligible({
  required VerificationMode from,
  required VerificationMode to,
  required bool policyApproved,
  required bool explicitMigration,
  required bool reconciled,
  required bool oldEpochFenced,
  required int unresolvedJobs,
}) =>
    from != VerificationMode.unknown &&
    to != VerificationMode.unknown &&
    from != to &&
    policyApproved &&
    explicitMigration &&
    reconciled &&
    oldEpochFenced &&
    unresolvedJobs == 0;

/// The reference policy deliberately grants no provisional server/hybrid access.
/// Local mode has no transport dependency. This is not an entitlement evaluator.
bool backendLocalAuthorityCandidate(VerificationMode mode) =>
    mode == VerificationMode.local;

/// Freshness predicate for a previously authenticated snapshot, not an access grant.
/// Caller must supply the durable current watermark and trusted monotonic time.
/// Only explicitly approved bounded caching is considered; no local receipt fallback.
bool backendSnapshotFresh({
  required bool policyApproved,
  required bool sameBinding,
  required bool latestAccepted,
  required int issuedAtMs,
  required int expiresAtMs,
  required int nowMs,
  required int maxOfflineMs,
}) {
  if (!policyApproved ||
      !sameBinding ||
      !latestAccepted ||
      maxOfflineMs <= 0 ||
      maxOfflineMs > maxSafeRevision ||
      issuedAtMs < 0 ||
      nowMs < issuedAtMs ||
      expiresAtMs <= issuedAtMs ||
      expiresAtMs > maxSafeRevision ||
      nowMs >= expiresAtMs)
    return false;
  return nowMs - issuedAtMs < maxOfflineMs;
}

/// Candidate completion ownership rules. The policy must still be approved,
/// persisted for the job, and checked by the native/server settlement coordinator.
bool backendCompletionOwnerEligible({
  required VerificationMode mode,
  required StoreProvider provider,
  required CompletionAction action,
  required BackendCompletionOwner owner,
  required bool policyApproved,
  required bool durableDeliveryConfirmed,
  required bool exclusiveOwner,
}) {
  if (!policyApproved ||
      !durableDeliveryConfirmed ||
      !exclusiveOwner ||
      owner == BackendCompletionOwner.none ||
      mode == VerificationMode.unknown)
    return false;
  if (provider == StoreProvider.apple) {
    return action == CompletionAction.finish &&
        owner == BackendCompletionOwner.native;
  }
  if (provider != StoreProvider.google ||
      (action != CompletionAction.acknowledge &&
          action != CompletionAction.consume))
    return false;
  if (mode == VerificationMode.local)
    return owner == BackendCompletionOwner.native;
  if (mode == VerificationMode.serverBacked)
    return owner == BackendCompletionOwner.server;
  return mode ==
      VerificationMode.hybrid; // Explicit exclusive owner, no dual dispatch.
}
