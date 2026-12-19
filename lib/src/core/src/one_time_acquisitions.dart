part of 'domain_models.dart';

enum AcquisitionOrigin { checkout, outsideApp, preorder, family }

enum AcquisitionStatus { pending, applied, unchanged, conflict, unavailable }

/// Independent, verified provider facts. Never construct from checkout success.
final class AcquisitionEvidence {
  AcquisitionEvidence({
    required this.transaction,
    required this.origin,
    required Map<String, int> refunded,
    required this.freshUntil,
    this.reversal = false,
    this.newCreditAuthorized = false,
    this.localMatch = false,
    this.recipientBound = false,
    this.releaseAt,
  }) : refunded = Map.unmodifiable(refunded);
  final TransactionSnapshot transaction;
  final AcquisitionOrigin origin;

  /// Cumulative totals for every item, including explicit zeroes.
  final Map<String, int> refunded;
  final DateTime freshUntil;
  final DateTime? releaseAt;
  final bool reversal, newCreditAuthorized, localMatch, recipientBound;
}

/// The host applies each signed delta to the source identified by key.
/// A positive adjustment restores a prior deduction, never a new purchase.
final class AcquisitionChange {
  const AcquisitionChange._(
    this.key,
    this.itemId,
    this.productKey,
    this.delta,
    this.adjustment,
    this.expiresAt,
  );
  final String key, itemId, productKey;
  final int delta;
  final bool adjustment;
  final DateTime? expiresAt;
}

typedef AcquisitionRead = ({AcquisitionEvidence evidence, JsonMap? checkpoint});

/// Trusted integration port. Read evidence and checkpoint in a consistent scope.
/// Commit must compare the active binding, proof revision and prior checkpoint,
/// apply changes and durably enqueue any completion in the same transaction.
abstract interface class AcquisitionHost {
  bool active(PurchaseSdkConfig config, int epoch);
  DateTime trustedNow();
  Future<CheckoutSnapshot> launch(
    PurchaseSdkConfig config,
    int epoch,
    List<PurchaseRequest> lines,
    AcquisitionOrigin origin,
  );
  Future<AcquisitionRead?> read(
    PurchaseSdkConfig config,
    int epoch,
    String transactionRef,
  );
  Future<bool> commit(
    PurchaseSdkConfig config,
    int epoch,
    AcquisitionRead expected,
    JsonMap checkpoint,
    List<AcquisitionChange> changes,
    CompletionAction? enqueue,
  );
}

final class OneTimeAcquisitions {
  OneTimeAcquisitions(this.config, this.host, this.epoch, this.current) {
    if (config.context.account == null || epoch <= 0 || !_active)
      _invalid('inactive account');
  }
  final PurchaseSdkConfig config;
  final AcquisitionHost host;
  final int epoch;
  final bool Function() current;
  bool get _active => current() && host.active(config, epoch);
  bool get _apple => config.context.store.provider == StoreProvider.apple;
  ProductDefinition _definition(StoreProductRef ref) {
    final matches = config.products.where((p) => p.storeRefs.contains(ref));
    if (matches.length != 1 || ref.store != config.context.store)
      _invalid('unmapped product');
    return matches.single;
  }

  ProductKind _validate(
    List<StoreProductRef> refs,
    List<int> quantities,
    AcquisitionOrigin origin,
  ) {
    if (refs.isEmpty ||
        refs.length > (_apple ? 1 : 8) ||
        refs.map((r) => r.sku).toSet().length != refs.length)
      _invalid('cart');
    final kind = _definition(refs.first).kind;
    if (![
          ProductKind.nonConsumable,
          ProductKind.consumable,
          ProductKind.rental,
        ].contains(kind) ||
        (refs.length > 1 &&
            (kind == ProductKind.rental ||
                origin == AcquisitionOrigin.preorder)) ||
        (origin == AcquisitionOrigin.family &&
            (!_apple || kind != ProductKind.nonConsumable)) ||
        (origin == AcquisitionOrigin.preorder &&
            (_apple || kind != ProductKind.nonConsumable)))
      _invalid('unsupported acquisition');
    for (var n = 0; n < refs.length; n++) {
      final p = _definition(refs[n]);
      if (p.kind != kind ||
          (kind != ProductKind.consumable && quantities[n] != 1) ||
          (_apple && quantities[n] > 10) ||
          (!_apple && refs[n].purchaseOptionId == null))
        _invalid('line');
    }
    return kind;
  }

  /// A host checkout is a single operation, including all Play lines.
  Future<CheckoutSnapshot> checkout(
    List<PurchaseRequest> requests, {
    bool preorder = false,
  }) async {
    final lines = List<PurchaseRequest>.unmodifiable(requests);
    final origin = preorder
        ? AcquisitionOrigin.preorder
        : AcquisitionOrigin.checkout;
    final kind = _validate(
      lines.map((l) => l.product).toList(),
      lines.map((l) => l.quantity).toList(),
      origin,
    );
    if (!_apple &&
        config.verificationMode == VerificationMode.local &&
        (lines.length > 1 || kind == ProductKind.rental || preorder))
      _invalid('requires authoritative line evidence');
    for (final line in lines) {
      if (line.context != config.context ||
          line.operationId != lines.first.operationId ||
          line.configRevision != config.revision ||
          line.productKey != _definition(line.product).key)
        _invalid('checkout scope');
    }
    if (!_active) throw StateError('Inactive acquisition session');
    final result = await host.launch(config, epoch, lines, origin);
    if (!_active ||
        result.context != config.context ||
        result.operationId != lines.first.operationId)
      throw StateError('Checkout outcome unknown');
    return result;
  }

  /// Limits are cumulative, never increments. Omitted limits mean full delivery.
  Future<AcquisitionStatus> reconcile(
    String transactionRef, {
    Map<String, int>? deliverThrough,
  }) async {
    _id(transactionRef, 'transactionRef');
    final limits = deliverThrough == null
        ? null
        : Map<String, int>.unmodifiable(deliverThrough);
    if (!_active) return AcquisitionStatus.unavailable;
    final read = await host.read(config, epoch, transactionRef);
    if (!_active || read == null) return AcquisitionStatus.unavailable;
    final e = read.evidence,
        t = e.transaction,
        old = read.checkpoint,
        now = host.trustedNow();
    final family = e.origin == AcquisitionOrigin.family;
    final local = config.verificationMode == VerificationMode.local;
    if (t.context != config.context ||
        t.transactionRef != transactionRef ||
        !now.isUtc ||
        !e.freshUntil.isUtc ||
        t.observedAt.isAfter(now) ||
        !now.isBefore(e.freshUntil) ||
        t.verificationState !=
            (local
                ? VerificationState.locallyVerified
                : VerificationState.serverVerified) ||
        (config.verificationMode == VerificationMode.hybrid && !e.localMatch) ||
        t.ownershipType !=
            (family ? OwnershipType.familyShared : OwnershipType.purchased) ||
        (family && !e.recipientBound))
      return AcquisitionStatus.unavailable;
    final lines = t.items.toList()
      ..sort((a, b) => a.itemId.compareTo(b.itemId));
    final kind = _validate(
      lines.map((l) => l.product).toList(),
      lines.map((l) => l.quantity).toList(),
      e.origin,
    );
    final consumable = kind == ProductKind.consumable,
        rental = kind == ProductKind.rental;
    if (local &&
        !_apple &&
        (lines.length > 1 || rental || e.origin == AcquisitionOrigin.preorder))
      return AcquisitionStatus.unavailable;
    if (t.purchaseState == PurchaseState.pending)
      return AcquisitionStatus.pending;
    if (![
          PurchaseState.purchased,
          PurchaseState.refunded,
          PurchaseState.revoked,
          PurchaseState.expired,
        ].contains(t.purchaseState) ||
        t.purchasedAt == null ||
        t.purchasedAt!.isAfter(now) ||
        (t.purchaseState == PurchaseState.expired && !rental))
      return AcquisitionStatus.unavailable;
    if (e.origin == AcquisitionOrigin.preorder &&
        (e.releaseAt == null ||
            !e.releaseAt!.isUtc ||
            now.isBefore(e.releaseAt!)))
      return AcquisitionStatus.pending;
    if (e.refunded.length != lines.length ||
        (limits != null && limits.length != lines.length))
      return AcquisitionStatus.conflict;
    String digest(JsonMap input) =>
        sha256.convert(utf8.encode(_canonical(input))).toString();
    final identity = digest({
      'context': t.context.toJson(),
      'transaction': transactionRef,
      'origin': e.origin.name,
      'items': lines.map((l) => l.toJson()).toList(),
      'purchase': t.purchasedAt!.toIso8601String(),
      'release': e.releaseAt?.toIso8601String(),
      'config': config.configHash,
    });
    final facts = digest({
      'state': t.purchaseState.name,
      'refunds': e.refunded,
      'reversal': e.reversal,
    });
    if (old != null &&
        (old['identity'] != identity ||
            (old['revision'] as int) > t.revision ||
            (old['revision'] == t.revision && old['facts'] != facts) ||
            (old['time'] as int) > now.millisecondsSinceEpoch))
      return AcquisitionStatus.conflict;
    if (old == null &&
        consumable &&
        (t.deliveryState == DeliveryState.confirmed ||
            t.completionState != CompletionState.notEligible))
      return AcquisitionStatus.unavailable;
    final prior = old?['items'] as JsonMap?;
    final records = <String, Object?>{}, changes = <AcquisitionChange>[];
    var complete = true;
    for (final line in lines) {
      final id = line.itemId, q = line.quantity, p = _definition(line.product);
      final previous = prior?[id] as JsonMap?;
      if (old != null && previous == null) return AcquisitionStatus.conflict;
      final delivered = previous?['delivered'] as int? ?? 0;
      final previousRefund = previous?['refund'] as int? ?? 0;
      final previousNet = previous?['net'] as int? ?? 0;
      if (previous != null &&
          (previous['delivered'] is! int ||
              previous['net'] is! int ||
              previous['refund'] is! int ||
              previous['expired'] is! bool ||
              delivered < 0 ||
              delivered > q ||
              previousRefund < 0 ||
              previousRefund > q ||
              previousNet !=
                  (previous['expired'] == true
                      ? 0
                      : delivered < q - previousRefund
                      ? delivered
                      : q - previousRefund))) {
        return AcquisitionStatus.conflict;
      }
      final refund = e.refunded[id], limit = limits == null ? q : limits[id];
      if (refund == null ||
          refund < 0 ||
          refund > q ||
          limit == null ||
          limit < delivered ||
          limit > q ||
          (refund < previousRefund && !e.reversal) ||
          ([
                PurchaseState.revoked,
                PurchaseState.refunded,
              ].contains(t.purchaseState) &&
              refund != q))
        return AcquisitionStatus.conflict;
      DateTime? expiry;
      if (rental) {
        if (_apple) {
          expiry = t.purchasedAt!.add(Duration(seconds: p.fixedTermSeconds!));
          if (line.effectiveUntil != null && line.effectiveUntil != expiry)
            return AcquisitionStatus.conflict;
        } else {
          expiry = line.effectiveUntil;
          if (expiry == null || line.effectiveFrom == null)
            return AcquisitionStatus.unavailable;
        }
      } else if (line.effectiveUntil != null) {
        return AcquisitionStatus.conflict;
      }
      if (line.effectiveFrom?.isAfter(now) == true)
        return AcquisitionStatus.pending;
      final expired =
          t.purchaseState == PurchaseState.expired ||
          (expiry != null && !now.isBefore(expiry));
      if (previous?['expired'] == true && !expired)
        return AcquisitionStatus.conflict;
      final allowed = expired ? 0 : q - refund;
      // A refund on a partly delivered purchase cannot initiate a new credit.
      final cap = refund > 0 && limit > delivered ? delivered : limit;
      final desired = cap < allowed ? cap : allowed;
      final total = desired > delivered ? desired : delivered;
      if (consumable && total > delivered && !e.newCreditAuthorized)
        return AcquisitionStatus.unavailable;
      final net = total < allowed ? total : allowed;
      records[id] = {
        'net': net,
        'delivered': total,
        'refund': refund,
        'expired': expired,
      };
      if (net != previousNet) {
        final key = digest({
          'store': t.context.store.toJson(),
          'transaction': transactionRef,
          'line': id,
          'revision': t.revision,
          'net': net,
          'delivered': total,
        });
        changes.add(
          AcquisitionChange._(
            key,
            id,
            p.key,
            net - previousNet,
            net < previousNet || refund < previousRefund,
            family ? e.freshUntil : expiry,
          ),
        );
      }
      if (total != q || expired || refund != 0) complete = false;
    }
    final queued = old?['queued'] == true;
    final enqueue =
        complete &&
            !queued &&
            !family &&
            !rental &&
            t.completionState == CompletionState.notEligible
        ? (_apple
              ? CompletionAction.finish
              : consumable
              ? CompletionAction.consume
              : CompletionAction.acknowledge)
        : null;
    final next = <String, Object?>{
      'identity': identity,
      'revision': t.revision,
      'facts': facts,
      'items': records,
      'queued': queued || enqueue != null,
      'time': now.millisecondsSinceEpoch,
      'freshUntil': e.freshUntil.millisecondsSinceEpoch,
    };
    if (old != null &&
        _canonical({...old, 'time': next['time']}) == _canonical(next))
      return AcquisitionStatus.unchanged;
    if (!_active) return AcquisitionStatus.unavailable;
    return await host.commit(
              config,
              epoch,
              read,
              next,
              List.unmodifiable(changes),
              enqueue,
            ) &&
            _active
        ? AcquisitionStatus.applied
        : AcquisitionStatus.conflict;
  }
}
