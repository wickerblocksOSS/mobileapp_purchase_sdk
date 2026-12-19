part of 'backend_contract.dart';

enum PermanentDecision {
  verified,
  denied,
  pending,
  disagreement,
  unavailable,
  invalid,
  stale,
}

/// A point-in-time verification result. Delivery and settlement are separate.
final class PermanentResult {
  const PermanentResult._(
    this.decision, {
    this.retryAfterMs,
    this.cached = false,
    this.owner = BackendCompletionOwner.none,
  });
  final PermanentDecision decision;
  final int? retryAfterMs;
  final bool cached;
  final BackendCompletionOwner owner;
}

/// The host must atomically compare the stream version and active binding,
/// then persist the watermark and target record together. No raw proof here.
abstract interface class VerificationJournal {
  ({int version, String? digest, JsonMap? record}) read(
    BackendScope scope,
    String target,
  );
  bool commit(
    BackendScope scope,
    String target,
    int expectedVersion,
    int version,
    String digest,
    JsonMap record,
  );
}

enum LocalPurchaseState { purchased, revoked, pending, unknown }

/// Callers supply independent, scoped native verification for hybrid decisions.
typedef LocalPurchaseReader =
    Future<LocalPurchaseState> Function(
      BackendScope scope,
      String target,
      String sku,
    );

final class PermanentVerification {
  PermanentVerification({
    required this.config,
    required this.scope,
    required this.transport,
    required this.journal,
    required this.trustedNowMs,
    required this.isCurrent,
    this.local,
    this.timeout = const Duration(seconds: 10),
  }) {
    final s = scope.toJson(), store = config.context.store;
    if (!isCurrent() ||
        ![
          VerificationMode.serverBacked,
          VerificationMode.hybrid,
        ].contains(config.verificationMode) ||
        (config.verificationMode == VerificationMode.hybrid) !=
            (local != null) ||
        s['subjectRef'] != config.context.account?.subjectRef ||
        s['configHash'] != config.configHash ||
        s['backendRef'] != config.backendContractRef ||
        s['provider'] != store.provider.name ||
        s['appId'] != store.appId ||
        s['environment'] != store.environment.name ||
        timeout <= Duration.zero ||
        timeout > const Duration(seconds: 60))
      _bad();
  }
  final PurchaseSdkConfig config;
  final BackendScope scope;
  final VerificationTransport transport;
  final VerificationJournal journal;
  final int Function() trustedNowMs;
  final bool Function() isCurrent;
  final LocalPurchaseReader? local;
  final Duration timeout;
  bool _running = false;
  bool get _active =>
      isCurrent() && transport.isAuthenticated(scope, background: false);

  /// Pass evidence only on submission. Reconcile using the same opaque target.
  Future<PermanentResult> verify({
    required String target,
    required String sku,
    required String requestId,
    BackendEvidenceRef? evidence,
  }) async {
    const unavailable = PermanentResult._(PermanentDecision.unavailable);
    const invalid = PermanentResult._(PermanentDecision.invalid);
    const stale = PermanentResult._(PermanentDecision.stale);
    if (_running) return unavailable;
    _running = true;
    try {
      if (!_active) return unavailable;
      final products = config.products.where(
        (p) =>
            p.kind == ProductKind.nonConsumable &&
            p.storeRefs.any(
              (r) => r.store == config.context.store && r.sku == sku,
            ),
      );
      if (products.length != 1 ||
          products.single.storeRefs
                  .where((r) => r.store == config.context.store && r.sku == sku)
                  .length !=
              1)
        return invalid;
      final op = evidence == null
          ? BackendOperation.fetchTransactionStatus
          : BackendOperation.submitEvidence;
      final payload = _digest({
        'sku': sku,
        'targetRef': target,
        'evidenceRef': evidence?.value,
      });
      final q = BackendRequest(
        scope: scope,
        operation: op,
        requestId: requestId,
        idempotencyKey: _digest({
          'binding': scope.bindingDigest,
          'operation': op.name,
          'payload': payload,
        }),
        payloadDigest: payload,
        targetRef: target,
      );
      final old = journal.read(scope, target);
      final prior = old.record;
      if (prior != null && prior['sku'] != sku) return invalid;
      final fence = BackendFence(
        streamDigest: scope.streamDigest,
        priorVersion: old.version,
        priorDigest: old.digest,
      );
      final check = await fence.check(
        request: q,
        transport: transport,
        trustedNowMs: trustedNowMs,
        evidence: evidence,
        timeout: timeout,
      );
      if (!_active) return stale;
      if (check == BackendCheck.invalid) return invalid;
      if (check == BackendCheck.stale || check == BackendCheck.replay)
        return stale;
      final reply = fence._validated;
      final now = _num(trustedNowMs());
      if (prior != null && prior['target'] != target) return invalid;
      if (prior != null && now < _num(prior['seen'])) return stale;
      if (reply == null) {
        if (!fence._timedOut ||
            evidence != null ||
            local == null ||
            config.offlinePolicy != OfflinePolicy.boundedTerm ||
            prior == null ||
            prior['decision'] != 'verified' ||
            !backendSnapshotFresh(
              policyApproved: true,
              sameBinding: prior['binding'] == scope.bindingDigest,
              latestAccepted: prior['version'] == old.version,
              issuedAtMs: _num(prior['issued']),
              expiresAtMs: _num(prior['expires']),
              nowMs: now,
              maxOfflineMs: (config.maxOfflineSeconds ?? 0) * 1000,
            ))
          return unavailable;
        final state = await local!(scope, target, sku).timeout(timeout);
        final end = _num(trustedNowMs());
        if (!_active ||
            end < now ||
            end >= _num(prior['expires']) ||
            end - _num(prior['issued']) >=
                (config.maxOfflineSeconds ?? 0) * 1000 ||
            journal.read(scope, target).version != old.version)
          return stale;
        return state == LocalPurchaseState.purchased
            ? const PermanentResult._(PermanentDecision.verified, cached: true)
            : unavailable;
      }
      var decision = check == BackendCheck.rejected
          ? PermanentDecision.denied
          : PermanentDecision.pending;
      var owner = BackendCompletionOwner.none;
      var revision = prior?['revision'] as int? ?? 0;
      var fact = prior?['fact'];
      if (check == BackendCheck.accepted) {
        final p = _object(reply['payload']);
        final items = p['items'] as List<Object?>;
        if (items.length != 1) return invalid;
        final item = _object(items.single);
        if (item['sku'] != sku ||
            item['quantity'] != 1 ||
            item['validUntilMs'] != null)
          return invalid;
        final next = _num(p['lifecycleVersion']);
        final fingerprint = _digest(p);
        if (next < revision || (next == revision && fingerprint != fact)) {
          decision = PermanentDecision.disagreement;
        } else {
          revision = next;
          fact = fingerprint;
          owner = _named(p['completionOwner'], BackendCompletionOwner.values);
          final apple = config.context.store.provider == StoreProvider.apple;
          if ((apple && owner != BackendCompletionOwner.native) ||
              (!apple &&
                  config.verificationMode == VerificationMode.serverBacked &&
                  owner != BackendCompletionOwner.server) ||
              owner == BackendCompletionOwner.none ||
              (prior?['owner'] != null && prior?['owner'] != owner.name))
            return invalid;
          if (item['refundedQuantity'] == 1 ||
              ['refunded', 'revoked', 'expired'].contains(item['state'])) {
            decision = PermanentDecision.denied;
          } else if (item['state'] == 'purchased' &&
              item['validFromMs'] != null &&
              _num(item['validFromMs']) <= now) {
            decision = PermanentDecision.verified;
            if (local != null) {
              LocalPurchaseState state;
              try {
                state = await local!(scope, target, sku).timeout(timeout);
              } catch (_) {
                state = LocalPurchaseState.unknown;
              }
              if (state != LocalPurchaseState.purchased)
                decision = state == LocalPurchaseState.revoked
                    ? PermanentDecision.disagreement
                    : PermanentDecision.pending;
            }
          }
        }
      }
      final end = _num(trustedNowMs());
      if (!_active || end < now || end >= _num(reply['expiresAtMs']))
        return stale;
      final record = <String, Object?>{
        'binding': scope.bindingDigest,
        'target': target,
        'sku': sku,
        'revision': revision,
        'fact': fact,
        'owner': owner == BackendCompletionOwner.none
            ? (prior?['owner'])
            : owner.name,
        'seen': end,
        'issued': reply['issuedAtMs'],
        'expires': reply['expiresAtMs'],
        'version': fence.version,
        'decision': decision.name,
      };
      if (!journal.commit(
        scope,
        target,
        old.version,
        fence.version,
        fence.responseDigest!,
        record,
      ))
        return stale;
      return PermanentResult._(
        decision,
        retryAfterMs: reply['retryAfterMs'] as int?,
        owner: decision == PermanentDecision.verified
            ? owner
            : BackendCompletionOwner.none,
      );
    } on FormatException {
      return invalid;
    } catch (_) {
      return unavailable;
    } finally {
      _running = false;
    }
  }
}
