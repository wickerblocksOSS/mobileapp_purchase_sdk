part of 'domain_models.dart';

final class PurchaseRequest extends SdkValue {
  PurchaseRequest({
    required this.context,
    required this.operationId,
    required this.productKey,
    required this.product,
    required this.selectionFingerprint,
    required this.quantity,
    required this.configRevision,
  }) {
    _id(operationId, 'operationId');
    _id(productKey, 'productKey');
    _id(selectionFingerprint, 'selectionFingerprint');
    _quantity(quantity, 'quantity');
    _revision(configRevision, 'configRevision');
    if (context.store != product.store) _invalid('purchase context');
    _known(product.store.provider, 'purchase provider');
    _known(product.store.environment, 'purchase environment');
    _known(product.kind, 'purchase product kind');
  }

  final PurchaseContext context;
  final String operationId;
  final String productKey;
  final StoreProductRef product;
  final String selectionFingerprint;
  final int quantity;
  final int configRevision;

  factory PurchaseRequest.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'operationId',
      'productKey',
      'product',
      'selectionFingerprint',
      'quantity',
      'configRevision',
    });
    return PurchaseRequest(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      operationId: _string(json['operationId'], 'operationId'),
      productKey: _string(json['productKey'], 'productKey'),
      product: StoreProductRef.fromJson(_map(json['product'], 'product')),
      selectionFingerprint: _string(
        json['selectionFingerprint'],
        'selectionFingerprint',
      ),
      quantity: _integer(json['quantity'], 'quantity'),
      configRevision: _integer(json['configRevision'], 'configRevision'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'operationId': operationId,
    'productKey': productKey,
    'product': product.toJson(),
    'selectionFingerprint': selectionFingerprint,
    'quantity': quantity,
    'configRevision': configRevision,
  };

  PurchaseRequest copyWith({
    PurchaseContext? context,
    String? operationId,
    String? productKey,
    StoreProductRef? product,
    String? selectionFingerprint,
    int? quantity,
    int? configRevision,
  }) {
    return PurchaseRequest(
      context: context ?? this.context,
      operationId: operationId ?? this.operationId,
      productKey: productKey ?? this.productKey,
      product: product ?? this.product,
      selectionFingerprint: selectionFingerprint ?? this.selectionFingerprint,
      quantity: quantity ?? this.quantity,
      configRevision: configRevision ?? this.configRevision,
    );
  }
}

final class ProductQuery extends SdkValue {
  ProductQuery({required this.context, required List<String> productKeys})
    : productKeys = _freeze(productKeys, key: (value) => value) {
    _unique(productKeys, 'productKeys');
    for (final key in productKeys) {
      _id(key, 'productKey');
    }
  }

  final PurchaseContext context;
  final List<String> productKeys;

  factory ProductQuery.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'context', 'productKeys'});
    return ProductQuery(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      productKeys: _list<String>(
        json['productKeys'],
        'productKeys',
        (value) => _string(value, 'productKeys'),
      ),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'productKeys': productKeys,
  };

  ProductQuery copyWith({PurchaseContext? context, List<String>? productKeys}) {
    return ProductQuery(
      context: context ?? this.context,
      productKeys: productKeys ?? this.productKeys,
    );
  }
}

final class CheckoutSnapshot extends SdkValue {
  CheckoutSnapshot({
    required this.context,
    required this.operationId,
    required this.attemptId,
    required this.state,
    required this.revision,
    required this.observedAt,
    this.error,
  }) {
    _id(operationId, 'operationId');
    _id(attemptId, 'attemptId');
    _revision(revision, 'revision');
    _utc(observedAt, 'observedAt');
  }

  final PurchaseContext context;
  final String operationId;
  final String attemptId;
  final CheckoutState state;
  final int revision;
  final DateTime observedAt;
  final SdkError? error;

  factory CheckoutSnapshot.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'operationId',
      'attemptId',
      'state',
      'revision',
      'observedAt',
      'error',
    });
    return CheckoutSnapshot(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      operationId: _string(json['operationId'], 'operationId'),
      attemptId: _string(json['attemptId'], 'attemptId'),
      state: _enum(
        json['state'],
        CheckoutState.values,
        CheckoutState.unknown,
        'state',
      ),
      revision: _integer(json['revision'], 'revision'),
      observedAt: _date(json['observedAt'], 'observedAt'),
      error: json['error'] == null
          ? null
          : SdkError.fromJson(_map(json['error'], 'error')),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'operationId': operationId,
    'attemptId': attemptId,
    'state': state.name,
    'revision': revision,
    'observedAt': observedAt.toIso8601String(),
    'error': error?.toJson(),
  };

  CheckoutSnapshot copyWith({
    PurchaseContext? context,
    String? operationId,
    String? attemptId,
    CheckoutState? state,
    int? revision,
    DateTime? observedAt,
    SdkError? error,
    bool clearError = false,
  }) {
    if (clearError && error != null) _invalid('error copy');
    return CheckoutSnapshot(
      context: context ?? this.context,
      operationId: operationId ?? this.operationId,
      attemptId: attemptId ?? this.attemptId,
      state: state ?? this.state,
      revision: revision ?? this.revision,
      observedAt: observedAt ?? this.observedAt,
      error: clearError ? null : error ?? this.error,
    );
  }
}

final class TransactionItem extends SdkValue {
  TransactionItem({
    required this.itemId,
    required this.product,
    required this.quantity,
    this.effectiveFrom,
    this.effectiveUntil,
    this.offerId,
  }) {
    _id(itemId, 'itemId');
    _quantity(quantity, 'quantity');
    if (effectiveFrom case final value?) _utc(value, 'effectiveFrom');
    if (effectiveUntil case final value?) _utc(value, 'effectiveUntil');
    if (offerId case final value?) _id(value, 'offerId');
    _interval(effectiveFrom, effectiveUntil, 'item validity');
  }

  final String itemId;
  final StoreProductRef product;
  final int quantity;
  final DateTime? effectiveFrom;
  final DateTime? effectiveUntil;
  final String? offerId;

  factory TransactionItem.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'itemId',
      'product',
      'quantity',
      'effectiveFrom',
      'effectiveUntil',
      'offerId',
    });
    return TransactionItem(
      itemId: _string(json['itemId'], 'itemId'),
      product: StoreProductRef.fromJson(_map(json['product'], 'product')),
      quantity: _integer(json['quantity'], 'quantity'),
      effectiveFrom: json['effectiveFrom'] == null
          ? null
          : _date(json['effectiveFrom'], 'effectiveFrom'),
      effectiveUntil: json['effectiveUntil'] == null
          ? null
          : _date(json['effectiveUntil'], 'effectiveUntil'),
      offerId: json['offerId'] == null
          ? null
          : _string(json['offerId'], 'offerId'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'itemId': itemId,
    'product': product.toJson(),
    'quantity': quantity,
    'effectiveFrom': effectiveFrom?.toIso8601String(),
    'effectiveUntil': effectiveUntil?.toIso8601String(),
    'offerId': offerId,
  };

  TransactionItem copyWith({
    String? itemId,
    StoreProductRef? product,
    int? quantity,
    DateTime? effectiveFrom,
    bool clearEffectiveFrom = false,
    DateTime? effectiveUntil,
    bool clearEffectiveUntil = false,
    String? offerId,
    bool clearOfferId = false,
  }) {
    if (clearEffectiveFrom && effectiveFrom != null)
      _invalid('effectiveFrom copy');
    if (clearEffectiveUntil && effectiveUntil != null)
      _invalid('effectiveUntil copy');
    if (clearOfferId && offerId != null) _invalid('offerId copy');
    return TransactionItem(
      itemId: itemId ?? this.itemId,
      product: product ?? this.product,
      quantity: quantity ?? this.quantity,
      effectiveFrom: clearEffectiveFrom
          ? null
          : effectiveFrom ?? this.effectiveFrom,
      effectiveUntil: clearEffectiveUntil
          ? null
          : effectiveUntil ?? this.effectiveUntil,
      offerId: clearOfferId ? null : offerId ?? this.offerId,
    );
  }
}

/// Read-only observation; not accepted as a verified transaction command.
final class TransactionSnapshot extends SdkValue {
  TransactionSnapshot({
    required this.context,
    required this.transactionRef,
    required List<TransactionItem> items,
    required this.purchaseState,
    required this.verificationState,
    required this.deliveryState,
    required this.completionState,
    required this.ownershipType,
    required this.revision,
    required this.observedAt,
    this.purchasedAt,
    this.originalTransactionRef,
  }) : items = _freeze(items) {
    _id(transactionRef, 'transactionRef');
    _revision(revision, 'revision');
    _utc(observedAt, 'observedAt');
    if (purchasedAt case final value?) _utc(value, 'purchasedAt');
    if (originalTransactionRef case final value?)
      _id(value, 'originalTransactionRef');
    if (items.isEmpty) _invalid('transaction items');
    _unique(items.map((item) => item.itemId), 'transaction item IDs');
    var totalQuantity = 0;
    for (final item in items) {
      if (item.quantity > maxPurchaseQuantity - totalQuantity) {
        _invalid('transaction quantity overflow');
      }
      totalQuantity += item.quantity;
      if (item.product.store != context.store) _invalid('transaction context');
    }
  }

  final PurchaseContext context;
  final String transactionRef;
  final List<TransactionItem> items;
  final PurchaseState purchaseState;
  final VerificationState verificationState;
  final DeliveryState deliveryState;
  final CompletionState completionState;
  final OwnershipType ownershipType;
  final int revision;
  final DateTime observedAt;
  final DateTime? purchasedAt;
  final String? originalTransactionRef;

  factory TransactionSnapshot.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'transactionRef',
      'items',
      'purchaseState',
      'verificationState',
      'deliveryState',
      'completionState',
      'ownershipType',
      'revision',
      'observedAt',
      'purchasedAt',
      'originalTransactionRef',
    });
    return TransactionSnapshot(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      items: _list<TransactionItem>(
        json['items'],
        'items',
        (value) => TransactionItem.fromJson(_map(value, 'items')),
      ),
      purchaseState: _enum(
        json['purchaseState'],
        PurchaseState.values,
        PurchaseState.unknown,
        'purchaseState',
      ),
      verificationState: _enum(
        json['verificationState'],
        VerificationState.values,
        VerificationState.unknown,
        'verificationState',
      ),
      deliveryState: _enum(
        json['deliveryState'],
        DeliveryState.values,
        DeliveryState.unknown,
        'deliveryState',
      ),
      completionState: _enum(
        json['completionState'],
        CompletionState.values,
        CompletionState.unknown,
        'completionState',
      ),
      ownershipType: _enum(
        json['ownershipType'],
        OwnershipType.values,
        OwnershipType.unknown,
        'ownershipType',
      ),
      revision: _integer(json['revision'], 'revision'),
      observedAt: _date(json['observedAt'], 'observedAt'),
      purchasedAt: json['purchasedAt'] == null
          ? null
          : _date(json['purchasedAt'], 'purchasedAt'),
      originalTransactionRef: json['originalTransactionRef'] == null
          ? null
          : _string(json['originalTransactionRef'], 'originalTransactionRef'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'transactionRef': transactionRef,
    'items': items.map((value) => value.toJson()).toList(growable: false),
    'purchaseState': purchaseState.name,
    'verificationState': verificationState.name,
    'deliveryState': deliveryState.name,
    'completionState': completionState.name,
    'ownershipType': ownershipType.name,
    'revision': revision,
    'observedAt': observedAt.toIso8601String(),
    'purchasedAt': purchasedAt?.toIso8601String(),
    'originalTransactionRef': originalTransactionRef,
  };

  TransactionSnapshot copyWith({
    PurchaseContext? context,
    String? transactionRef,
    List<TransactionItem>? items,
    PurchaseState? purchaseState,
    VerificationState? verificationState,
    DeliveryState? deliveryState,
    CompletionState? completionState,
    OwnershipType? ownershipType,
    int? revision,
    DateTime? observedAt,
    DateTime? purchasedAt,
    bool clearPurchasedAt = false,
    String? originalTransactionRef,
    bool clearOriginalTransactionRef = false,
  }) {
    if (clearPurchasedAt && purchasedAt != null) _invalid('purchasedAt copy');
    if (clearOriginalTransactionRef && originalTransactionRef != null)
      _invalid('originalTransactionRef copy');
    return TransactionSnapshot(
      context: context ?? this.context,
      transactionRef: transactionRef ?? this.transactionRef,
      items: items ?? this.items,
      purchaseState: purchaseState ?? this.purchaseState,
      verificationState: verificationState ?? this.verificationState,
      deliveryState: deliveryState ?? this.deliveryState,
      completionState: completionState ?? this.completionState,
      ownershipType: ownershipType ?? this.ownershipType,
      revision: revision ?? this.revision,
      observedAt: observedAt ?? this.observedAt,
      purchasedAt: clearPurchasedAt ? null : purchasedAt ?? this.purchasedAt,
      originalTransactionRef: clearOriginalTransactionRef
          ? null
          : originalTransactionRef ?? this.originalTransactionRef,
    );
  }
}

final class VerificationSnapshot extends SdkValue {
  VerificationSnapshot({
    required this.context,
    required this.transactionRef,
    required this.state,
    required this.source,
    required this.observedAt,
    required this.revision,
    this.reasonCode,
  }) {
    _id(transactionRef, 'transactionRef');
    _utc(observedAt, 'observedAt');
    _revision(revision, 'revision');
    if (reasonCode case final value?) _id(value, 'reasonCode');
  }

  final PurchaseContext context;
  final String transactionRef;
  final VerificationState state;
  final EvidenceSource source;
  final DateTime observedAt;
  final int revision;
  final String? reasonCode;

  factory VerificationSnapshot.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'transactionRef',
      'state',
      'source',
      'observedAt',
      'revision',
      'reasonCode',
    });
    return VerificationSnapshot(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      state: _enum(
        json['state'],
        VerificationState.values,
        VerificationState.unknown,
        'state',
      ),
      source: _enum(
        json['source'],
        EvidenceSource.values,
        EvidenceSource.unknown,
        'source',
      ),
      observedAt: _date(json['observedAt'], 'observedAt'),
      revision: _integer(json['revision'], 'revision'),
      reasonCode: json['reasonCode'] == null
          ? null
          : _string(json['reasonCode'], 'reasonCode'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'transactionRef': transactionRef,
    'state': state.name,
    'source': source.name,
    'observedAt': observedAt.toIso8601String(),
    'revision': revision,
    'reasonCode': reasonCode,
  };

  VerificationSnapshot copyWith({
    PurchaseContext? context,
    String? transactionRef,
    VerificationState? state,
    EvidenceSource? source,
    DateTime? observedAt,
    int? revision,
    String? reasonCode,
    bool clearReasonCode = false,
  }) {
    if (clearReasonCode && reasonCode != null) _invalid('reasonCode copy');
    return VerificationSnapshot(
      context: context ?? this.context,
      transactionRef: transactionRef ?? this.transactionRef,
      state: state ?? this.state,
      source: source ?? this.source,
      observedAt: observedAt ?? this.observedAt,
      revision: revision ?? this.revision,
      reasonCode: clearReasonCode ? null : reasonCode ?? this.reasonCode,
    );
  }
}

final class DeliveryRecord extends SdkValue {
  DeliveryRecord({
    required this.context,
    required this.deliveryId,
    required this.transactionRef,
    required this.itemId,
    required this.benefitKey,
    required this.idempotencyKey,
    required this.quantity,
    required this.state,
    required this.mappingRevision,
    this.confirmedAt,
  }) {
    _id(deliveryId, 'deliveryId');
    _id(transactionRef, 'transactionRef');
    _id(itemId, 'itemId');
    _id(benefitKey, 'benefitKey');
    _id(idempotencyKey, 'idempotencyKey');
    _quantity(quantity, 'quantity');
    _revision(mappingRevision, 'mappingRevision');
    if (confirmedAt case final value?) _utc(value, 'confirmedAt');
  }

  final PurchaseContext context;
  final String deliveryId;
  final String transactionRef;
  final String itemId;
  final String benefitKey;
  final String idempotencyKey;
  final int quantity;
  final DeliveryState state;
  final int mappingRevision;
  final DateTime? confirmedAt;

  factory DeliveryRecord.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'deliveryId',
      'transactionRef',
      'itemId',
      'benefitKey',
      'idempotencyKey',
      'quantity',
      'state',
      'mappingRevision',
      'confirmedAt',
    });
    return DeliveryRecord(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      deliveryId: _string(json['deliveryId'], 'deliveryId'),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      itemId: _string(json['itemId'], 'itemId'),
      benefitKey: _string(json['benefitKey'], 'benefitKey'),
      idempotencyKey: _string(json['idempotencyKey'], 'idempotencyKey'),
      quantity: _integer(json['quantity'], 'quantity'),
      state: _enum(
        json['state'],
        DeliveryState.values,
        DeliveryState.unknown,
        'state',
      ),
      mappingRevision: _integer(json['mappingRevision'], 'mappingRevision'),
      confirmedAt: json['confirmedAt'] == null
          ? null
          : _date(json['confirmedAt'], 'confirmedAt'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'deliveryId': deliveryId,
    'transactionRef': transactionRef,
    'itemId': itemId,
    'benefitKey': benefitKey,
    'idempotencyKey': idempotencyKey,
    'quantity': quantity,
    'state': state.name,
    'mappingRevision': mappingRevision,
    'confirmedAt': confirmedAt?.toIso8601String(),
  };

  DeliveryRecord copyWith({
    PurchaseContext? context,
    String? deliveryId,
    String? transactionRef,
    String? itemId,
    String? benefitKey,
    String? idempotencyKey,
    int? quantity,
    DeliveryState? state,
    int? mappingRevision,
    DateTime? confirmedAt,
    bool clearConfirmedAt = false,
  }) {
    if (clearConfirmedAt && confirmedAt != null) _invalid('confirmedAt copy');
    return DeliveryRecord(
      context: context ?? this.context,
      deliveryId: deliveryId ?? this.deliveryId,
      transactionRef: transactionRef ?? this.transactionRef,
      itemId: itemId ?? this.itemId,
      benefitKey: benefitKey ?? this.benefitKey,
      idempotencyKey: idempotencyKey ?? this.idempotencyKey,
      quantity: quantity ?? this.quantity,
      state: state ?? this.state,
      mappingRevision: mappingRevision ?? this.mappingRevision,
      confirmedAt: clearConfirmedAt ? null : confirmedAt ?? this.confirmedAt,
    );
  }
}

/// Confirmation request, not direct mutation or proof of delivery.
final class DeliveryConfirmation extends SdkValue {
  DeliveryConfirmation({
    required this.context,
    required this.operationId,
    required this.deliveryId,
    required this.idempotencyKey,
    required this.confirmationRef,
    required this.expectedRevision,
  }) {
    _id(operationId, 'operationId');
    _id(deliveryId, 'deliveryId');
    _id(idempotencyKey, 'idempotencyKey');
    _id(confirmationRef, 'confirmationRef');
    _revision(expectedRevision, 'expectedRevision');
  }

  final PurchaseContext context;
  final String operationId;
  final String deliveryId;
  final String idempotencyKey;
  final String confirmationRef;
  final int expectedRevision;

  factory DeliveryConfirmation.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'operationId',
      'deliveryId',
      'idempotencyKey',
      'confirmationRef',
      'expectedRevision',
    });
    return DeliveryConfirmation(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      operationId: _string(json['operationId'], 'operationId'),
      deliveryId: _string(json['deliveryId'], 'deliveryId'),
      idempotencyKey: _string(json['idempotencyKey'], 'idempotencyKey'),
      confirmationRef: _string(json['confirmationRef'], 'confirmationRef'),
      expectedRevision: _integer(json['expectedRevision'], 'expectedRevision'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'operationId': operationId,
    'deliveryId': deliveryId,
    'idempotencyKey': idempotencyKey,
    'confirmationRef': confirmationRef,
    'expectedRevision': expectedRevision,
  };

  DeliveryConfirmation copyWith({
    PurchaseContext? context,
    String? operationId,
    String? deliveryId,
    String? idempotencyKey,
    String? confirmationRef,
    int? expectedRevision,
  }) {
    return DeliveryConfirmation(
      context: context ?? this.context,
      operationId: operationId ?? this.operationId,
      deliveryId: deliveryId ?? this.deliveryId,
      idempotencyKey: idempotencyKey ?? this.idempotencyKey,
      confirmationRef: confirmationRef ?? this.confirmationRef,
      expectedRevision: expectedRevision ?? this.expectedRevision,
    );
  }
}

/// Future guarded command; no raw native finish/consume operation.
final class CompletionRequest extends SdkValue {
  CompletionRequest({
    required this.context,
    required this.operationId,
    required this.transactionRef,
    required this.action,
    required this.expectedRevision,
  }) {
    _id(operationId, 'operationId');
    _id(transactionRef, 'transactionRef');
    _revision(expectedRevision, 'expectedRevision');
    _known(action, 'completion action');
  }

  final PurchaseContext context;
  final String operationId;
  final String transactionRef;
  final CompletionAction action;
  final int expectedRevision;

  factory CompletionRequest.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'operationId',
      'transactionRef',
      'action',
      'expectedRevision',
    });
    return CompletionRequest(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      operationId: _string(json['operationId'], 'operationId'),
      transactionRef: _string(json['transactionRef'], 'transactionRef'),
      action: _enum(
        json['action'],
        CompletionAction.values,
        CompletionAction.unknown,
        'action',
      ),
      expectedRevision: _integer(json['expectedRevision'], 'expectedRevision'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'operationId': operationId,
    'transactionRef': transactionRef,
    'action': action.name,
    'expectedRevision': expectedRevision,
  };

  CompletionRequest copyWith({
    PurchaseContext? context,
    String? operationId,
    String? transactionRef,
    CompletionAction? action,
    int? expectedRevision,
  }) {
    return CompletionRequest(
      context: context ?? this.context,
      operationId: operationId ?? this.operationId,
      transactionRef: transactionRef ?? this.transactionRef,
      action: action ?? this.action,
      expectedRevision: expectedRevision ?? this.expectedRevision,
    );
  }
}
