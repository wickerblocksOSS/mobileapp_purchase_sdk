part of 'domain_models.dart';

final class CatalogIssue extends SdkValue {
  CatalogIssue({required this.product, required this.error});

  final StoreProductRef product;
  final SdkError error;

  factory CatalogIssue.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'product', 'error'});
    return CatalogIssue(
      product: StoreProductRef.fromJson(_map(json['product'], 'product')),
      error: SdkError.fromJson(_map(json['error'], 'error')),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'product': product.toJson(),
    'error': error.toJson(),
  };

  CatalogIssue copyWith({StoreProductRef? product, SdkError? error}) {
    return CatalogIssue(
      product: product ?? this.product,
      error: error ?? this.error,
    );
  }
}

final class CatalogResult extends SdkValue {
  CatalogResult({
    required this.context,
    required List<CatalogProduct> products,
    required List<CatalogIssue> issues,
    required List<StoreProductRef> missing,
    required List<StoreProductRef> unfetched,
    required this.observedAt,
  }) : products = _freeze(products),
       issues = _freeze(issues),
       missing = _freeze(missing),
       unfetched = _freeze(unfetched) {
    _utc(observedAt, 'observedAt');
    final refs = <StoreProductRef>[
      ...products.map((product) => product.ref),
      ...missing,
      ...unfetched,
    ];
    _unique(refs.map((ref) => ref.identityKey), 'catalog classification');
    for (final ref in [...refs, ...issues.map((issue) => issue.product)]) {
      if (ref.store != context.store) _invalid('catalog scope');
    }
    _unique(issues.map((issue) => issue.product.identityKey), 'catalog issues');
  }

  final PurchaseContext context;
  final List<CatalogProduct> products;
  final List<CatalogIssue> issues;
  final List<StoreProductRef> missing;
  final List<StoreProductRef> unfetched;
  final DateTime observedAt;

  factory CatalogResult.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'products',
      'issues',
      'missing',
      'unfetched',
      'observedAt',
    });
    return CatalogResult(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      products: _list<CatalogProduct>(
        json['products'],
        'products',
        (value) => CatalogProduct.fromJson(_map(value, 'products')),
      ),
      issues: _list<CatalogIssue>(
        json['issues'],
        'issues',
        (value) => CatalogIssue.fromJson(_map(value, 'issues')),
      ),
      missing: _list<StoreProductRef>(
        json['missing'],
        'missing',
        (value) => StoreProductRef.fromJson(_map(value, 'missing')),
      ),
      unfetched: _list<StoreProductRef>(
        json['unfetched'],
        'unfetched',
        (value) => StoreProductRef.fromJson(_map(value, 'unfetched')),
      ),
      observedAt: _date(json['observedAt'], 'observedAt'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'products': products.map((value) => value.toJson()).toList(growable: false),
    'issues': issues.map((value) => value.toJson()).toList(growable: false),
    'missing': missing.map((value) => value.toJson()).toList(growable: false),
    'unfetched': unfetched
        .map((value) => value.toJson())
        .toList(growable: false),
    'observedAt': observedAt.toIso8601String(),
  };

  CatalogResult copyWith({
    PurchaseContext? context,
    List<CatalogProduct>? products,
    List<CatalogIssue>? issues,
    List<StoreProductRef>? missing,
    List<StoreProductRef>? unfetched,
    DateTime? observedAt,
  }) {
    return CatalogResult(
      context: context ?? this.context,
      products: products ?? this.products,
      issues: issues ?? this.issues,
      missing: missing ?? this.missing,
      unfetched: unfetched ?? this.unfetched,
      observedAt: observedAt ?? this.observedAt,
    );
  }
}

final class CapabilityResult extends SdkValue {
  CapabilityResult({
    required this.capability,
    required this.status,
    required this.scope,
    required this.source,
    required this.observedAt,
    this.reasonCode,
    this.product,
    this.platformCapabilityKey,
  }) {
    _utc(observedAt, 'observedAt');
    if (reasonCode case final value?) _id(value, 'reasonCode');
    if (platformCapabilityKey case final value?)
      _id(value, 'platformCapabilityKey');
    if (capability == CapabilityKind.platformExtension &&
        platformCapabilityKey == null) {
      _invalid('platform capability key');
    }
    if (scope == CapabilityScope.product && product == null) {
      _invalid('capability product scope');
    }
  }

  final CapabilityKind capability;
  final CapabilityStatus status;
  final CapabilityScope scope;
  final EvidenceSource source;
  final DateTime observedAt;
  final String? reasonCode;
  final StoreProductRef? product;
  final String? platformCapabilityKey;

  factory CapabilityResult.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'capability',
      'status',
      'scope',
      'source',
      'observedAt',
      'reasonCode',
      'product',
      'platformCapabilityKey',
    });
    return CapabilityResult(
      capability: _enum(
        json['capability'],
        CapabilityKind.values,
        CapabilityKind.unknown,
        'capability',
      ),
      status: _enum(
        json['status'],
        CapabilityStatus.values,
        CapabilityStatus.unknown,
        'status',
      ),
      scope: _enum(
        json['scope'],
        CapabilityScope.values,
        CapabilityScope.unknown,
        'scope',
      ),
      source: _enum(
        json['source'],
        EvidenceSource.values,
        EvidenceSource.unknown,
        'source',
      ),
      observedAt: _date(json['observedAt'], 'observedAt'),
      reasonCode: json['reasonCode'] == null
          ? null
          : _string(json['reasonCode'], 'reasonCode'),
      product: json['product'] == null
          ? null
          : StoreProductRef.fromJson(_map(json['product'], 'product')),
      platformCapabilityKey: json['platformCapabilityKey'] == null
          ? null
          : _string(json['platformCapabilityKey'], 'platformCapabilityKey'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'capability': capability.name,
    'status': status.name,
    'scope': scope.name,
    'source': source.name,
    'observedAt': observedAt.toIso8601String(),
    'reasonCode': reasonCode,
    'product': product?.toJson(),
    'platformCapabilityKey': platformCapabilityKey,
  };

  CapabilityResult copyWith({
    CapabilityKind? capability,
    CapabilityStatus? status,
    CapabilityScope? scope,
    EvidenceSource? source,
    DateTime? observedAt,
    String? reasonCode,
    bool clearReasonCode = false,
    StoreProductRef? product,
    bool clearProduct = false,
    String? platformCapabilityKey,
    bool clearPlatformCapabilityKey = false,
  }) {
    if (clearReasonCode && reasonCode != null) _invalid('reasonCode copy');
    if (clearProduct && product != null) _invalid('product copy');
    if (clearPlatformCapabilityKey && platformCapabilityKey != null)
      _invalid('platformCapabilityKey copy');
    return CapabilityResult(
      capability: capability ?? this.capability,
      status: status ?? this.status,
      scope: scope ?? this.scope,
      source: source ?? this.source,
      observedAt: observedAt ?? this.observedAt,
      reasonCode: clearReasonCode ? null : reasonCode ?? this.reasonCode,
      product: clearProduct ? null : product ?? this.product,
      platformCapabilityKey: clearPlatformCapabilityKey
          ? null
          : platformCapabilityKey ?? this.platformCapabilityKey,
    );
  }
}

final class CapabilityReport extends SdkValue {
  CapabilityReport({
    required this.context,
    required List<CapabilityResult> capabilities,
  }) : capabilities = _freeze(capabilities) {
    for (final capability in capabilities) {
      if (capability.product case final product?) {
        if (product.store != context.store) _invalid('capability context');
      }
    }
  }

  final PurchaseContext context;
  final List<CapabilityResult> capabilities;

  factory CapabilityReport.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'context', 'capabilities'});
    return CapabilityReport(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      capabilities: _list<CapabilityResult>(
        json['capabilities'],
        'capabilities',
        (value) => CapabilityResult.fromJson(_map(value, 'capabilities')),
      ),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'capabilities': capabilities
        .map((value) => value.toJson())
        .toList(growable: false),
  };

  CapabilityReport copyWith({
    PurchaseContext? context,
    List<CapabilityResult>? capabilities,
  }) {
    return CapabilityReport(
      context: context ?? this.context,
      capabilities: capabilities ?? this.capabilities,
    );
  }
}
