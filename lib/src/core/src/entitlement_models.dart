part of 'domain_models.dart';

/// Read-only evidence projection; not an authority to grant access.
final class EntitlementGrant extends SdkValue {
  EntitlementGrant({
    required this.context,
    required this.grantId,
    required this.entitlementKey,
    required this.transactionRef,
    required this.itemId,
    required this.state,
    required this.authority,
    required this.effectiveFrom,
    this.expiresAt,
    this.revokedAt,
    this.lastVerifiedAt,
    required this.configRevision,
  }) {
    _id(grantId, 'grantId');
    _id(entitlementKey, 'entitlementKey');
    _id(transactionRef, 'transactionRef');
    _id(itemId, 'itemId');
    _utc(effectiveFrom, 'effectiveFrom');
    if (expiresAt case final value?) _utc(value, 'expiresAt');
    if (revokedAt case final value?) _utc(value, 'revokedAt');
    if (lastVerifiedAt case final value?) _utc(value, 'lastVerifiedAt');
    _revision(configRevision, 'configRevision');
    _interval(effectiveFrom, expiresAt, 'grant validity');
  }

  final PurchaseContext context;
  final String grantId;
  final String entitlementKey;
  final String transactionRef;
  final String itemId;
  final EntitlementState state;
  final EvidenceSource authority;
  final DateTime effectiveFrom;
  final DateTime? expiresAt;
  final DateTime? revokedAt;
  final DateTime? lastVerifiedAt;
  final int configRevision;

  factory EntitlementGrant.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'grantId',
      'entitlementKey',
      'transactionRef',
      'itemId',
      'state',
      'authority',
      'effectiveFrom',
      'expiresAt',
      'revokedAt',
      'lastVerifiedAt',
      'configRevision',
    });
    return EntitlementGrant(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      grantId: _string(json['grantId'], 'grantId'),
      entitlementKey: _string(json['entitlementKey'], 'entitlementKey'),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      itemId: _string(json['itemId'], 'itemId'),
      state: _enum(
        json['state'],
        EntitlementState.values,
        EntitlementState.unknown,
        'state',
      ),
      authority: _enum(
        json['authority'],
        EvidenceSource.values,
        EvidenceSource.unknown,
        'authority',
      ),
      effectiveFrom: _date(json['effectiveFrom'], 'effectiveFrom'),
      expiresAt: json['expiresAt'] == null
          ? null
          : _date(json['expiresAt'], 'expiresAt'),
      revokedAt: json['revokedAt'] == null
          ? null
          : _date(json['revokedAt'], 'revokedAt'),
      lastVerifiedAt: json['lastVerifiedAt'] == null
          ? null
          : _date(json['lastVerifiedAt'], 'lastVerifiedAt'),
      configRevision: _integer(json['configRevision'], 'configRevision'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'grantId': grantId,
    'entitlementKey': entitlementKey,
    'transactionRef': transactionRef,
    'itemId': itemId,
    'state': state.name,
    'authority': authority.name,
    'effectiveFrom': effectiveFrom.toIso8601String(),
    'expiresAt': expiresAt?.toIso8601String(),
    'revokedAt': revokedAt?.toIso8601String(),
    'lastVerifiedAt': lastVerifiedAt?.toIso8601String(),
    'configRevision': configRevision,
  };

  EntitlementGrant copyWith({
    PurchaseContext? context,
    String? grantId,
    String? entitlementKey,
    String? transactionRef,
    String? itemId,
    EntitlementState? state,
    EvidenceSource? authority,
    DateTime? effectiveFrom,
    DateTime? expiresAt,
    bool clearExpiresAt = false,
    DateTime? revokedAt,
    bool clearRevokedAt = false,
    DateTime? lastVerifiedAt,
    bool clearLastVerifiedAt = false,
    int? configRevision,
  }) {
    if (clearExpiresAt && expiresAt != null) _invalid('expiresAt copy');
    if (clearRevokedAt && revokedAt != null) _invalid('revokedAt copy');
    if (clearLastVerifiedAt && lastVerifiedAt != null)
      _invalid('lastVerifiedAt copy');
    return EntitlementGrant(
      context: context ?? this.context,
      grantId: grantId ?? this.grantId,
      entitlementKey: entitlementKey ?? this.entitlementKey,
      transactionRef: transactionRef ?? this.transactionRef,
      itemId: itemId ?? this.itemId,
      state: state ?? this.state,
      authority: authority ?? this.authority,
      effectiveFrom: effectiveFrom ?? this.effectiveFrom,
      expiresAt: clearExpiresAt ? null : expiresAt ?? this.expiresAt,
      revokedAt: clearRevokedAt ? null : revokedAt ?? this.revokedAt,
      lastVerifiedAt: clearLastVerifiedAt
          ? null
          : lastVerifiedAt ?? this.lastVerifiedAt,
      configRevision: configRevision ?? this.configRevision,
    );
  }
}

final class EntitlementSnapshot extends SdkValue {
  EntitlementSnapshot({
    required this.context,
    required this.entitlementKey,
    required this.state,
    required this.freshness,
    required List<EntitlementGrant> grants,
    required this.revision,
    required this.observedAt,
    this.validUntil,
    this.reasonCode,
  }) : grants = _freeze(grants) {
    _id(entitlementKey, 'entitlementKey');
    _revision(revision, 'revision');
    _utc(observedAt, 'observedAt');
    if (validUntil case final value?) _utc(value, 'validUntil');
    if (reasonCode case final value?) _id(value, 'reasonCode');
    _unique(grants.map((grant) => grant.grantId), 'grant IDs');
    for (final grant in grants) {
      if (grant.context != context || grant.entitlementKey != entitlementKey) {
        _invalid('grant scope');
      }
    }
  }

  final PurchaseContext context;
  final String entitlementKey;
  final EntitlementState state;
  final VerificationState freshness;
  final List<EntitlementGrant> grants;
  final int revision;
  final DateTime observedAt;
  final DateTime? validUntil;
  final String? reasonCode;

  factory EntitlementSnapshot.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'entitlementKey',
      'state',
      'freshness',
      'grants',
      'revision',
      'observedAt',
      'validUntil',
      'reasonCode',
    });
    return EntitlementSnapshot(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      entitlementKey: _string(json['entitlementKey'], 'entitlementKey'),
      state: _enum(
        json['state'],
        EntitlementState.values,
        EntitlementState.unknown,
        'state',
      ),
      freshness: _enum(
        json['freshness'],
        VerificationState.values,
        VerificationState.unknown,
        'freshness',
      ),
      grants: _list<EntitlementGrant>(
        json['grants'],
        'grants',
        (value) => EntitlementGrant.fromJson(_map(value, 'grants')),
      ),
      revision: _integer(json['revision'], 'revision'),
      observedAt: _date(json['observedAt'], 'observedAt'),
      validUntil: json['validUntil'] == null
          ? null
          : _date(json['validUntil'], 'validUntil'),
      reasonCode: json['reasonCode'] == null
          ? null
          : _string(json['reasonCode'], 'reasonCode'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'entitlementKey': entitlementKey,
    'state': state.name,
    'freshness': freshness.name,
    'grants': grants.map((value) => value.toJson()).toList(growable: false),
    'revision': revision,
    'observedAt': observedAt.toIso8601String(),
    'validUntil': validUntil?.toIso8601String(),
    'reasonCode': reasonCode,
  };

  EntitlementSnapshot copyWith({
    PurchaseContext? context,
    String? entitlementKey,
    EntitlementState? state,
    VerificationState? freshness,
    List<EntitlementGrant>? grants,
    int? revision,
    DateTime? observedAt,
    DateTime? validUntil,
    bool clearValidUntil = false,
    String? reasonCode,
    bool clearReasonCode = false,
  }) {
    if (clearValidUntil && validUntil != null) _invalid('validUntil copy');
    if (clearReasonCode && reasonCode != null) _invalid('reasonCode copy');
    return EntitlementSnapshot(
      context: context ?? this.context,
      entitlementKey: entitlementKey ?? this.entitlementKey,
      state: state ?? this.state,
      freshness: freshness ?? this.freshness,
      grants: grants ?? this.grants,
      revision: revision ?? this.revision,
      observedAt: observedAt ?? this.observedAt,
      validUntil: clearValidUntil ? null : validUntil ?? this.validUntil,
      reasonCode: clearReasonCode ? null : reasonCode ?? this.reasonCode,
    );
  }
}

final class SubscriptionSnapshot extends SdkValue {
  SubscriptionSnapshot({
    required this.context,
    required this.chainRef,
    required this.product,
    required this.state,
    this.autoRenew,
    required this.observedAt,
    required this.revision,
    this.effectiveFrom,
    this.expiresAt,
    this.predecessorRef,
    this.groupKey,
    this.graceExpiresAt,
    this.statusEffectiveAt,
    this.replacementEffectiveAt,
    this.offerKind,
    this.offerRef,
    this.authority,
  }) {
    _id(chainRef, 'chainRef');
    _utc(observedAt, 'observedAt');
    _revision(revision, 'revision');
    if (effectiveFrom case final value?) _utc(value, 'effectiveFrom');
    if (expiresAt case final value?) _utc(value, 'expiresAt');
    if (predecessorRef case final value?) _id(value, 'predecessorRef');
    if (groupKey case final value?) _id(value, 'groupKey');
    if (graceExpiresAt case final value?) {
      _utc(value, 'graceExpiresAt');
      if (expiresAt == null || !value.isAfter(expiresAt!)) {
        _invalid('subscription grace expiry');
      }
    }
    if (statusEffectiveAt case final value?) _utc(value, 'statusEffectiveAt');
    if (replacementEffectiveAt case final value?) {
      _utc(value, 'replacementEffectiveAt');
      if (predecessorRef == null) _invalid('subscription predecessor');
    }
    if (offerRef case final value?) _id(value, 'offerRef');
    if (product.store != context.store) _invalid('subscription scope');
    if (!<ProductKind>{
      ProductKind.autoRenewing,
      ProductKind.nonRenewing,
      ProductKind.prepaid,
      ProductKind.installment,
      ProductKind.unknown,
      ProductKind.platformExtension,
    }.contains(product.kind))
      _invalid('subscription kind');
    _interval(effectiveFrom, expiresAt, 'subscription validity');
  }

  final PurchaseContext context;
  final String chainRef;
  final StoreProductRef product;
  final SubscriptionState state;
  final bool? autoRenew;
  final DateTime observedAt;
  final int revision;
  final DateTime? effectiveFrom;
  final DateTime? expiresAt;
  final String? predecessorRef;
  final String? groupKey;

  /// Verified grace end, separate from the paid period end.
  final DateTime? graceExpiresAt;
  final DateTime? statusEffectiveAt;
  final DateTime? replacementEffectiveAt;
  final OfferKind? offerKind;

  /// Opaque, non-secret offer reference, not a storefront credential.
  final String? offerRef;
  final EvidenceSource? authority;

  factory SubscriptionSnapshot.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'chainRef',
      'product',
      'state',
      'autoRenew',
      'observedAt',
      'revision',
      'effectiveFrom',
      'expiresAt',
      'predecessorRef',
      'groupKey',
      'graceExpiresAt',
      'statusEffectiveAt',
      'replacementEffectiveAt',
      'offerKind',
      'offerRef',
      'authority',
    });
    return SubscriptionSnapshot(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      chainRef: _string(json['chainRef'], 'chainRef'),
      product: StoreProductRef.fromJson(_map(json['product'], 'product')),
      state: _enum(
        json['state'],
        SubscriptionState.values,
        SubscriptionState.unknown,
        'state',
      ),
      autoRenew: json['autoRenew'] == null
          ? null
          : _boolean(json['autoRenew'], 'autoRenew'),
      observedAt: _date(json['observedAt'], 'observedAt'),
      revision: _integer(json['revision'], 'revision'),
      effectiveFrom: json['effectiveFrom'] == null
          ? null
          : _date(json['effectiveFrom'], 'effectiveFrom'),
      expiresAt: json['expiresAt'] == null
          ? null
          : _date(json['expiresAt'], 'expiresAt'),
      predecessorRef: json['predecessorRef'] == null
          ? null
          : _string(json['predecessorRef'], 'predecessorRef'),
      groupKey: json['groupKey'] == null
          ? null
          : _string(json['groupKey'], 'groupKey'),
      graceExpiresAt: json['graceExpiresAt'] == null
          ? null
          : _date(json['graceExpiresAt'], 'graceExpiresAt'),
      statusEffectiveAt: json['statusEffectiveAt'] == null
          ? null
          : _date(json['statusEffectiveAt'], 'statusEffectiveAt'),
      replacementEffectiveAt: json['replacementEffectiveAt'] == null
          ? null
          : _date(json['replacementEffectiveAt'], 'replacementEffectiveAt'),
      offerKind: json['offerKind'] == null
          ? null
          : _enum(
              json['offerKind'],
              OfferKind.values,
              OfferKind.unknown,
              'offerKind',
            ),
      offerRef: json['offerRef'] == null
          ? null
          : _string(json['offerRef'], 'offerRef'),
      authority: json['authority'] == null
          ? null
          : _enum(
              json['authority'],
              EvidenceSource.values,
              EvidenceSource.unknown,
              'authority',
            ),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'chainRef': chainRef,
    'product': product.toJson(),
    'state': state.name,
    'autoRenew': autoRenew,
    'observedAt': observedAt.toIso8601String(),
    'revision': revision,
    'effectiveFrom': effectiveFrom?.toIso8601String(),
    'expiresAt': expiresAt?.toIso8601String(),
    'predecessorRef': predecessorRef,
    'groupKey': groupKey,
    if (graceExpiresAt != null)
      'graceExpiresAt': graceExpiresAt!.toIso8601String(),
    if (statusEffectiveAt != null)
      'statusEffectiveAt': statusEffectiveAt!.toIso8601String(),
    if (replacementEffectiveAt != null)
      'replacementEffectiveAt': replacementEffectiveAt!.toIso8601String(),
    if (offerKind != null) 'offerKind': offerKind!.name,
    if (offerRef != null) 'offerRef': offerRef,
    if (authority != null) 'authority': authority!.name,
  };

  SubscriptionSnapshot copyWith({
    PurchaseContext? context,
    String? chainRef,
    StoreProductRef? product,
    SubscriptionState? state,
    bool? autoRenew,
    bool clearAutoRenew = false,
    DateTime? observedAt,
    int? revision,
    DateTime? effectiveFrom,
    bool clearEffectiveFrom = false,
    DateTime? expiresAt,
    bool clearExpiresAt = false,
    String? predecessorRef,
    bool clearPredecessorRef = false,
    String? groupKey,
    bool clearGroupKey = false,
    DateTime? graceExpiresAt,
    bool clearGraceExpiresAt = false,
    DateTime? statusEffectiveAt,
    bool clearStatusEffectiveAt = false,
    DateTime? replacementEffectiveAt,
    bool clearReplacementEffectiveAt = false,
    OfferKind? offerKind,
    bool clearOfferKind = false,
    String? offerRef,
    bool clearOfferRef = false,
    EvidenceSource? authority,
    bool clearAuthority = false,
  }) {
    if (clearAutoRenew && autoRenew != null) _invalid('autoRenew copy');
    if (clearEffectiveFrom && effectiveFrom != null)
      _invalid('effectiveFrom copy');
    if (clearExpiresAt && expiresAt != null) _invalid('expiresAt copy');
    if (clearPredecessorRef && predecessorRef != null)
      _invalid('predecessorRef copy');
    if (clearGroupKey && groupKey != null) _invalid('groupKey copy');
    if (clearGraceExpiresAt && graceExpiresAt != null)
      _invalid('graceExpiresAt copy');
    if (clearStatusEffectiveAt && statusEffectiveAt != null)
      _invalid('statusEffectiveAt copy');
    if (clearReplacementEffectiveAt && replacementEffectiveAt != null)
      _invalid('replacementEffectiveAt copy');
    if (clearOfferKind && offerKind != null) _invalid('offerKind copy');
    if (clearOfferRef && offerRef != null) _invalid('offerRef copy');
    if (clearAuthority && authority != null) _invalid('authority copy');
    return SubscriptionSnapshot(
      context: context ?? this.context,
      chainRef: chainRef ?? this.chainRef,
      product: product ?? this.product,
      state: state ?? this.state,
      autoRenew: clearAutoRenew ? null : autoRenew ?? this.autoRenew,
      observedAt: observedAt ?? this.observedAt,
      revision: revision ?? this.revision,
      effectiveFrom: clearEffectiveFrom
          ? null
          : effectiveFrom ?? this.effectiveFrom,
      expiresAt: clearExpiresAt ? null : expiresAt ?? this.expiresAt,
      predecessorRef: clearPredecessorRef
          ? null
          : predecessorRef ?? this.predecessorRef,
      groupKey: clearGroupKey ? null : groupKey ?? this.groupKey,
      graceExpiresAt: clearGraceExpiresAt
          ? null
          : graceExpiresAt ?? this.graceExpiresAt,
      statusEffectiveAt: clearStatusEffectiveAt
          ? null
          : statusEffectiveAt ?? this.statusEffectiveAt,
      replacementEffectiveAt: clearReplacementEffectiveAt
          ? null
          : replacementEffectiveAt ?? this.replacementEffectiveAt,
      offerKind: clearOfferKind ? null : offerKind ?? this.offerKind,
      offerRef: clearOfferRef ? null : offerRef ?? this.offerRef,
      authority: clearAuthority ? null : authority ?? this.authority,
    );
  }
}

final class AdjustmentRecord extends SdkValue {
  AdjustmentRecord({
    required this.context,
    required this.adjustmentId,
    required this.transactionRef,
    required this.itemId,
    required this.idempotencyKey,
    required this.quantityDelta,
    required this.state,
    required this.reasonCode,
    required this.effectiveAt,
  }) {
    _id(adjustmentId, 'adjustmentId');
    _id(transactionRef, 'transactionRef');
    _id(itemId, 'itemId');
    _id(idempotencyKey, 'idempotencyKey');
    _id(reasonCode, 'reasonCode');
    _utc(effectiveAt, 'effectiveAt');
    if (quantityDelta == 0 ||
        quantityDelta < -maxPurchaseQuantity ||
        quantityDelta > maxPurchaseQuantity)
      _invalid('quantityDelta');
  }

  final PurchaseContext context;
  final String adjustmentId;
  final String transactionRef;
  final String itemId;
  final String idempotencyKey;
  final int quantityDelta;
  final AdjustmentState state;
  final String reasonCode;
  AdjustmentReason get reason => AdjustmentReason.values.firstWhere(
    (value) => value.name == reasonCode,
    orElse: () => AdjustmentReason.unknown,
  );
  final DateTime effectiveAt;

  factory AdjustmentRecord.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'adjustmentId',
      'transactionRef',
      'itemId',
      'idempotencyKey',
      'quantityDelta',
      'state',
      'reasonCode',
      'effectiveAt',
    });
    return AdjustmentRecord(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      adjustmentId: _string(json['adjustmentId'], 'adjustmentId'),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      itemId: _string(json['itemId'], 'itemId'),
      idempotencyKey: _string(json['idempotencyKey'], 'idempotencyKey'),
      quantityDelta: _integer(json['quantityDelta'], 'quantityDelta'),
      state: _enum(
        json['state'],
        AdjustmentState.values,
        AdjustmentState.unknown,
        'state',
      ),
      reasonCode: _string(json['reasonCode'], 'reasonCode'),
      effectiveAt: _date(json['effectiveAt'], 'effectiveAt'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'adjustmentId': adjustmentId,
    'transactionRef': transactionRef,
    'itemId': itemId,
    'idempotencyKey': idempotencyKey,
    'quantityDelta': quantityDelta,
    'state': state.name,
    'reasonCode': reasonCode,
    'effectiveAt': effectiveAt.toIso8601String(),
  };

  AdjustmentRecord copyWith({
    PurchaseContext? context,
    String? adjustmentId,
    String? transactionRef,
    String? itemId,
    String? idempotencyKey,
    int? quantityDelta,
    AdjustmentState? state,
    String? reasonCode,
    DateTime? effectiveAt,
  }) {
    return AdjustmentRecord(
      context: context ?? this.context,
      adjustmentId: adjustmentId ?? this.adjustmentId,
      transactionRef: transactionRef ?? this.transactionRef,
      itemId: itemId ?? this.itemId,
      idempotencyKey: idempotencyKey ?? this.idempotencyKey,
      quantityDelta: quantityDelta ?? this.quantityDelta,
      state: state ?? this.state,
      reasonCode: reasonCode ?? this.reasonCode,
      effectiveAt: effectiveAt ?? this.effectiveAt,
    );
  }
}
