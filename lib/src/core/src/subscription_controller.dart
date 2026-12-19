part of 'domain_models.dart';

enum SubscriptionChange {
  appleGroup,
  withTimeProration,
  chargeProratedPrice,
  withoutProration,
  chargeFullPrice,
  deferred,
}

/// Verified status of one store term. The host keeps proof and credentials native.
final class VerifiedTerm {
  VerifiedTerm({
    required this.status,
    required this.freshUntil,
    this.localMatch = false,
    this.initialPayments,
    this.subsequentPayments,
    this.remainingPayments,
    this.cancellationScheduled = false,
    this.extendAfter,
  }) {
    _utc(freshUntil, 'freshness');
    if (!freshUntil.isAfter(status.observedAt)) _invalid('freshness');
    if (extendAfter != null) _utc(extendAfter!, 'extension');
  }
  final SubscriptionSnapshot status;
  final DateTime freshUntil;
  final bool localMatch, cancellationScheduled;
  final int? initialPayments, subsequentPayments, remainingPayments;
  final DateTime? extendAfter;

  JsonMap toJson() => {
    'status': status.toJson(),
    'freshUntil': freshUntil.toIso8601String(),
    'localMatch': localMatch,
    'initial': initialPayments,
    'subsequent': subsequentPayments,
    'remaining': remainingPayments,
    'scheduled': cancellationScheduled,
    'extendAfter': extendAfter?.toIso8601String(),
  };
  factory VerifiedTerm.fromJson(JsonMap m) => VerifiedTerm(
    status: SubscriptionSnapshot.fromJson(m['status'] as JsonMap),
    freshUntil: DateTime.parse(m['freshUntil'] as String),
    localMatch: m['localMatch'] as bool,
    initialPayments: m['initial'] as int?,
    subsequentPayments: m['subsequent'] as int?,
    remainingPayments: m['remaining'] as int?,
    cancellationScheduled: m['scheduled'] as bool,
    extendAfter: m['extendAfter'] == null
        ? null
        : DateTime.parse(m['extendAfter'] as String),
  );
}

final class SubscriptionView {
  SubscriptionView._(
    this.revision,
    this.asOf,
    this.nextCheck,
    Map<String, EntitlementState> byTerm,
    Map<String, Set<String>> sources,
  ) : byTerm = Map.unmodifiable(byTerm),
      sources = Map.unmodifiable({
        for (final entry in sources.entries)
          entry.key: Set<String>.unmodifiable(entry.value),
      });
  final int revision;
  final DateTime asOf;

  /// Reconcile by this boundary before using the view again.
  final DateTime? nextCheck;
  final Map<String, EntitlementState> byTerm;

  /// Each key grants one benefit even when several independent terms cover it.
  final Map<String, Set<String>> sources;
}

typedef SubscriptionRead = ({JsonMap? checkpoint, List<VerifiedTerm> updates});

/// Authenticated host port. A null read indicates unavailable storage or authority.
/// Check the current session again at each dispatch and durable commit.
abstract interface class SubscriptionHost {
  bool active(PurchaseSdkConfig config, int epoch);
  DateTime trustedNow();
  Future<SubscriptionRead?> read(PurchaseSdkConfig config, int epoch);
  Future<bool> commit(
    PurchaseSdkConfig config,
    int epoch,
    SubscriptionRead expected,
    JsonMap checkpoint,
    SubscriptionView view,
  );
  Future<List<CatalogOffer>> offers(
    PurchaseSdkConfig config,
    int epoch,
    StoreProductRef product,
  );

  /// Revalidate the quote, eligibility, group or replacement proof and operation
  /// atomically with the host journal. Never substitute another selection.
  Future<CheckoutSnapshot> launch(
    PurchaseSdkConfig config,
    int epoch,
    String operationId,
    CatalogOffer offer,
    VerifiedTerm? origin,
    SubscriptionChange? change,
  );
}

final class SubscriptionController {
  SubscriptionController(this.config, this.host, this.epoch, this.current) {
    if (epoch <= 0 ||
        config.context.account == null ||
        !_active ||
        (!_apple && config.verificationMode == VerificationMode.local))
      _invalid('subscription authority');
  }
  final PurchaseSdkConfig config;
  final SubscriptionHost host;
  final int epoch;
  final bool Function() current;
  bool get _apple => config.context.store.provider == StoreProvider.apple;
  bool get _active => current() && host.active(config, epoch);
  void _guard() {
    if (!_active) throw StateError('Retired subscription session');
  }

  DateTime _now() {
    _guard();
    final now = host.trustedNow();
    _utc(now, 'trusted time');
    return now;
  }

  ProductDefinition _product(StoreProductRef ref) {
    if (ref.store != config.context.store ||
        !(_apple
                ? {ProductKind.autoRenewing, ProductKind.nonRenewing}
                : {
                    ProductKind.autoRenewing,
                    ProductKind.prepaid,
                    ProductKind.installment,
                  })
            .contains(ref.kind) ||
        (!_apple && ref.basePlanId == null))
      _invalid('subscription product');
    final matches = config.products.where(
      (p) => p.kind == ref.kind && p.storeRefs.contains(ref),
    );
    if (matches.length != 1) _invalid('subscription mapping');
    return matches.single;
  }

  void _validate(VerifiedTerm term, DateTime now) {
    final s = term.status, kind = s.product.kind, p = _product(s.product);
    final expected = config.verificationMode == VerificationMode.local
        ? EvidenceSource.nativeStore
        : EvidenceSource.backend;
    if (s.context != config.context ||
        s.authority != expected ||
        s.observedAt.isAfter(now) ||
        (s.statusEffectiveAt?.isAfter(s.observedAt) ?? false) ||
        (config.verificationMode == VerificationMode.hybrid &&
            !term.localMatch) ||
        s.predecessorRef == s.chainRef ||
        (s.predecessorRef == null) != (s.replacementEffectiveAt == null) ||
        (s.replacementEffectiveAt != null && s.effectiveFrom == null) ||
        (s.graceExpiresAt != null && s.state != SubscriptionState.grace))
      _invalid('subscription evidence');
    if (_apple && kind == ProductKind.autoRenewing && s.groupKey == null)
      _invalid('subscription group');
    if (kind == ProductKind.nonRenewing &&
        (s.autoRenew == true ||
            s.predecessorRef != null ||
            s.graceExpiresAt != null ||
            s.effectiveFrom == null ||
            s.expiresAt !=
                s.effectiveFrom!.add(Duration(seconds: p.fixedTermSeconds!))))
      _invalid('fixed term');
    if (kind == ProductKind.prepaid &&
        (s.autoRenew == true ||
            {
              SubscriptionState.grace,
              SubscriptionState.billingRetry,
              SubscriptionState.accountHold,
              SubscriptionState.paused,
            }.contains(s.state)))
      _invalid('prepaid status');
    if (term.extendAfter != null && kind != ProductKind.prepaid)
      _invalid('extension');
    final initial = term.initialPayments,
        subsequent = term.subsequentPayments,
        remaining = term.remainingPayments;
    if (kind == ProductKind.installment) {
      if (initial == null ||
          initial < 1 ||
          initial > 10000 ||
          subsequent == null ||
          subsequent < 0 ||
          subsequent > 10000 ||
          remaining == null ||
          remaining < 0 ||
          (remaining > initial && remaining > subsequent) ||
          (term.cancellationScheduled &&
              remaining > 0 &&
              s.state == SubscriptionState.cancelled))
        _invalid('commitment');
    } else if (initial != null ||
        subsequent != null ||
        remaining != null ||
        term.cancellationScheduled) {
      _invalid('unexpected commitment');
    }
  }

  Future<SubscriptionView> recover() async => (await _reconcile()).view;
  Future<({SubscriptionView view, Map<String, VerifiedTerm> terms})>
  _reconcile() async {
    _guard();
    final read = await host.read(config, epoch);
    final now = _now();
    if (read == null) throw StateError('Subscription status unavailable');
    final old = read.checkpoint;
    if (old != null &&
        (old['config'] != config.configHash ||
            (old['time'] as int) > now.millisecondsSinceEpoch))
      _invalid('subscription checkpoint');
    final terms = <String, VerifiedTerm>{};
    if (old != null) {
      for (final raw in old['terms'] as List<Object?>) {
        final term = VerifiedTerm.fromJson(raw as JsonMap);
        _validate(term, now);
        if (terms.containsKey(term.status.chainRef))
          _invalid('duplicate checkpoint term');
        terms[term.status.chainRef] = term;
      }
    }
    if (read.updates.length > 512) _invalid('subscription batch');
    final updates = read.updates.toList()
      ..sort((a, b) => a.status.revision.compareTo(b.status.revision));
    for (final term in updates) {
      _validate(term, now);
      final s = term.status, prior = terms[s.chainRef], before = prior?.status;
      if (before == null &&
          s.replacementEffectiveAt != null &&
          s.replacementEffectiveAt!.isBefore(s.effectiveFrom!))
        _invalid('early replacement');
      if (before != null) {
        if (before.revision > s.revision) continue;
        if (before.revision == s.revision) {
          if (_canonical(prior!.toJson()) != _canonical(term.toJson()))
            _invalid('conflicting subscription revision');
          continue;
        }
        if (before.product != s.product ||
            before.groupKey != s.groupKey ||
            before.predecessorRef != s.predecessorRef ||
            before.replacementEffectiveAt != s.replacementEffectiveAt ||
            before.observedAt.isAfter(s.observedAt) ||
            (before.effectiveFrom != null &&
                s.effectiveFrom != null &&
                s.effectiveFrom!.isBefore(before.effectiveFrom!)) ||
            (before.statusEffectiveAt != null &&
                (s.statusEffectiveAt == null ||
                    s.statusEffectiveAt!.isBefore(
                      before.statusEffectiveAt!,
                    ))) ||
            (before.state != SubscriptionState.pending &&
                before.expiresAt != null &&
                now.isBefore(before.expiresAt!) &&
                s.effectiveFrom != before.effectiveFrom &&
                s.effectiveFrom?.isAfter(now) == true) ||
            (before.state == SubscriptionState.revoked &&
                s.state != SubscriptionState.revoked) ||
            (before.state != SubscriptionState.pending &&
                s.state == SubscriptionState.pending))
          _invalid('subscription regression');
      }
      terms[s.chainRef] = term;
    }
    if (terms.length > 2048) _invalid('subscription capacity');
    DateTime? boundary;
    void schedule(DateTime? at) {
      if (at != null &&
          now.isBefore(at) &&
          (boundary == null || at.isBefore(boundary!)))
        boundary = at;
    }

    final superseded = <String>{};
    final successors = <String>{};
    for (final term in terms.values) {
      final s = term.status;
      final seen = <String>{s.chainRef};
      var parent = s.predecessorRef;
      while (parent != null) {
        if (!seen.add(parent) || !terms.containsKey(parent))
          _invalid('invalid predecessor');
        final previous = terms[parent]!.status;
        if (_apple &&
            (previous.groupKey == null || previous.groupKey != s.groupKey))
          _invalid('replacement group');
        parent = previous.predecessorRef;
      }
      if (s.predecessorRef != null &&
          !{
            SubscriptionState.pending,
            SubscriptionState.unknown,
          }.contains(s.state)) {
        if (!successors.add(s.predecessorRef!)) _invalid('ambiguous successor');
        schedule(s.replacementEffectiveAt);
        if (!now.isBefore(s.replacementEffectiveAt!))
          superseded.add(s.predecessorRef!);
      }
    }
    final states = <String, EntitlementState>{},
        sources = <String, Set<String>>{};
    final ids = terms.keys.toList()..sort();
    for (final id in ids) {
      final term = terms[id]!, s = term.status;
      final start = s.effectiveFrom, paid = s.expiresAt;
      final end = s.state == SubscriptionState.grace ? s.graceExpiresAt : paid;
      schedule(start);
      schedule(end);
      schedule(term.freshUntil);
      var state = EntitlementState.unknown;
      if (s.state == SubscriptionState.revoked) {
        state = EntitlementState.revoked;
      } else if (superseded.contains(id) ||
          s.state == SubscriptionState.expired) {
        state = EntitlementState.expired;
      } else if (!now.isBefore(term.freshUntil)) {
        state = EntitlementState.unknown;
      } else if ((s.replacementEffectiveAt?.isAfter(now) ?? false) ||
          (start?.isAfter(now) ?? false)) {
        state = EntitlementState.inactive;
      } else if ({
        SubscriptionState.billingRetry,
        SubscriptionState.accountHold,
        SubscriptionState.paused,
      }.contains(s.state)) {
        state = EntitlementState.suspended;
      } else if (start != null &&
          end != null &&
          {
            SubscriptionState.active,
            SubscriptionState.grace,
            SubscriptionState.cancelled,
          }.contains(s.state)) {
        state = !now.isBefore(end)
            ? EntitlementState.expired
            : s.state == SubscriptionState.grace
            ? EntitlementState.grace
            : EntitlementState.active;
      }
      states[id] = state;
      if (state == EntitlementState.active || state == EntitlementState.grace) {
        for (final key in _product(s.product).entitlementKeys) {
          (sources[key] ??= <String>{}).add(id);
        }
      }
    }
    final next = <String, Object?>{
      'config': config.configHash,
      'time': now.millisecondsSinceEpoch,
      'terms': [for (final id in ids) terms[id]!.toJson()],
      'states': {for (final id in ids) id: states[id]!.name},
    };
    final changed =
        old == null ||
        _canonical({...old, 'time': next['time'], 'revision': null}) !=
            _canonical({...next, 'revision': null});
    final revision = (old?['revision'] as int? ?? 0) + (changed ? 1 : 0);
    _revision(revision, 'subscription revision');
    next['revision'] = revision;
    final view = SubscriptionView._(revision, now, boundary, states, sources);
    _guard();
    if ((changed || old['time'] != next['time']) &&
        !await host.commit(config, epoch, read, next, view))
      throw StateError('Subscription checkpoint conflict');
    final after = _now();
    if (after.isBefore(now) || (boundary != null && !after.isBefore(boundary!)))
      throw StateError('Subscription refresh required');
    return (view: view, terms: terms);
  }

  Future<List<CatalogOffer>> offers(StoreProductRef product) async {
    _guard();
    _product(product);
    final list = await host.offers(config, epoch, product);
    final now = _now(), seen = <String>{};
    if (list.length > 128) _invalid('offer count');
    for (final offer in list) {
      if (offer.product != product ||
          !seen.add(offer.selectionFingerprint) ||
          offer.observedAt.isAfter(now) ||
          offer.expiresAt == null ||
          !now.isBefore(offer.expiresAt!) ||
          !{
            OfferKind.standard,
            OfferKind.introductory,
            OfferKind.promotional,
            if (_apple) OfferKind.winBack,
            if (product.kind == ProductKind.prepaid) OfferKind.prepaid,
            if (product.kind == ProductKind.installment) OfferKind.installment,
          }.contains(offer.kind) ||
          (product.kind == ProductKind.nonRenewing &&
              offer.kind != OfferKind.standard) ||
          (offer.kind == OfferKind.promotional &&
              config.verificationMode == VerificationMode.local) ||
          (product.kind == ProductKind.installment &&
              (offer.subscriptionTerms?.commitmentPayments == null ||
                  offer.subscriptionTerms?.subsequentCommitmentPayments ==
                      null)) ||
          (product.kind != ProductKind.installment &&
              offer.subscriptionTerms?.commitmentPayments != null) ||
          ({OfferKind.promotional, OfferKind.winBack}.contains(offer.kind) &&
              offer.offerId == null) ||
          offer.pricingPhases.any(
            (p) => p.recurrence == PricingRecurrence.unknown,
          ) ||
          offer.pricingPhases.map((p) => p.price.currency).toSet().length != 1)
        _invalid('subscription quote');
    }
    return List.unmodifiable(list);
  }

  Future<CheckoutSnapshot> purchase(
    String operationId,
    CatalogOffer quote, {
    String? predecessor,
    SubscriptionChange? change,
  }) async {
    _id(operationId, 'operation');
    if ((predecessor == null) != (change == null)) _invalid('replacement');
    VerifiedTerm? origin;
    if (predecessor != null) {
      final result = await _reconcile();
      origin = result.terms[predecessor];
      if (origin == null ||
          result.view.byTerm[predecessor] != EntitlementState.active)
        _invalid('inactive predecessor');
      final old = origin.status.product, target = quote.product;
      if (_apple) {
        if (change != SubscriptionChange.appleGroup ||
            old.kind != ProductKind.autoRenewing ||
            target.kind != ProductKind.autoRenewing ||
            target == old)
          _invalid('Apple replacement');
      } else if (target.kind == ProductKind.prepaid) {
        if (change != SubscriptionChange.chargeFullPrice ||
            (old == target &&
                (origin.extendAfter == null ||
                    _now().isBefore(origin.extendAfter!))))
          _invalid('prepaid extension');
      } else if (change == SubscriptionChange.appleGroup ||
          target.kind != ProductKind.autoRenewing ||
          old.kind != ProductKind.autoRenewing ||
          old == target ||
          (old.sku == target.sku &&
              !{
                SubscriptionChange.chargeFullPrice,
                SubscriptionChange.withoutProration,
              }.contains(change)))
        _invalid('Play replacement');
    }
    final currentQuotes = await offers(quote.product);
    final now = _now();
    // A refreshed timestamp may differ. Identity, prices and every other term must match.
    final exact = currentQuotes.where(
      (fresh) =>
          fresh.copyWith(
            observedAt: quote.observedAt,
            expiresAt: quote.expiresAt,
          ) ==
          quote,
    );
    if (quote.eligibility != CapabilityStatus.available ||
        quote.expiresAt == null ||
        quote.observedAt.isAfter(now) ||
        !now.isBefore(quote.expiresAt!) ||
        exact.length != 1 ||
        (origin != null &&
            (!now.isBefore(origin.freshUntil) ||
                !now.isBefore(origin.status.expiresAt!))))
      _invalid('offer changed');
    final result = await host.launch(
      config,
      epoch,
      operationId,
      exact.single,
      origin,
      change,
    );
    _guard();
    if (result.context != config.context || result.operationId != operationId)
      throw StateError('Unknown checkout outcome');
    return result;
  }
}
