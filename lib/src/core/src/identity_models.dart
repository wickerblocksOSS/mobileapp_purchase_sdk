part of 'domain_models.dart';

/// Store identity excludes application account binding.
final class StoreAppScope extends SdkValue {
  StoreAppScope({
    required this.provider,
    required this.environment,
    required this.appId,
  }) {
    _id(appId, 'appId');
    if (environment == StoreEnvironment.xcode &&
        provider != StoreProvider.apple) {
      _invalid('Xcode requires Apple');
    }
  }

  final StoreProvider provider;
  final StoreEnvironment environment;
  final String appId;

  factory StoreAppScope.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'provider', 'environment', 'appId'});
    return StoreAppScope(
      provider: _enum(
        json['provider'],
        StoreProvider.values,
        StoreProvider.unknown,
        'provider',
      ),
      environment: _enum(
        json['environment'],
        StoreEnvironment.values,
        StoreEnvironment.unknown,
        'environment',
      ),
      appId: _string(json['appId'], 'appId'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'provider': provider.name,
    'environment': environment.name,
    'appId': appId,
  };

  StoreAppScope copyWith({
    StoreProvider? provider,
    StoreEnvironment? environment,
    String? appId,
  }) {
    return StoreAppScope(
      provider: provider ?? this.provider,
      environment: environment ?? this.environment,
      appId: appId ?? this.appId,
    );
  }

  String get identityKey => _canonical(toJson());
}

/// Opaque host-authenticated reference; never a login or raw account identifier.
final class AccountContext extends SdkValue {
  AccountContext({required this.subjectRef, this.associationRef}) {
    _id(subjectRef, 'subjectRef');
    if (associationRef case final value?) _id(value, 'associationRef');
  }

  final String subjectRef;
  final String? associationRef;

  factory AccountContext.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'subjectRef', 'associationRef'});
    return AccountContext(
      subjectRef: _string(json['subjectRef'], 'subjectRef'),
      associationRef: json['associationRef'] == null
          ? null
          : _string(json['associationRef'], 'associationRef'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'subjectRef': subjectRef,
    'associationRef': associationRef,
  };

  AccountContext copyWith({
    String? subjectRef,
    String? associationRef,
    bool clearAssociationRef = false,
  }) {
    if (clearAssociationRef && associationRef != null)
      _invalid('associationRef copy');
    return AccountContext(
      subjectRef: subjectRef ?? this.subjectRef,
      associationRef: clearAssociationRef
          ? null
          : associationRef ?? this.associationRef,
    );
  }
}

/// Scope of local observation. Does not change store transaction identity.
final class PurchaseContext extends SdkValue {
  PurchaseContext({required this.store, this.account});

  final StoreAppScope store;
  final AccountContext? account;

  factory PurchaseContext.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'store', 'account'});
    return PurchaseContext(
      store: StoreAppScope.fromJson(_map(json['store'], 'store')),
      account: json['account'] == null
          ? null
          : AccountContext.fromJson(_map(json['account'], 'account')),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'store': store.toJson(),
    'account': account?.toJson(),
  };

  PurchaseContext copyWith({
    StoreAppScope? store,
    AccountContext? account,
    bool clearAccount = false,
  }) {
    if (clearAccount && account != null) _invalid('account copy');
    return PurchaseContext(
      store: store ?? this.store,
      account: clearAccount ? null : account ?? this.account,
    );
  }
}

final class StoreProductRef extends SdkValue {
  StoreProductRef({
    required this.store,
    required this.sku,
    required this.kind,
    this.basePlanId,
    this.purchaseOptionId,
  }) {
    _id(sku, 'sku');
    if (basePlanId case final value?) _id(value, 'basePlanId');
    if (purchaseOptionId case final value?) _id(value, 'purchaseOptionId');
    if (store.provider == StoreProvider.apple &&
        (basePlanId != null || purchaseOptionId != null)) {
      _invalid('Apple product selectors');
    }
    if (basePlanId != null && purchaseOptionId != null) {
      _invalid('product selectors');
    }
    if (store.provider == StoreProvider.google &&
        kind == ProductKind.nonRenewing) {
      _invalid('Google non-renewing subscription');
    }
    if (store.provider == StoreProvider.apple &&
        (kind == ProductKind.prepaid ||
            kind == ProductKind.installment ||
            kind == ProductKind.rental)) {
      _invalid('Apple native product kind');
    }
    if (basePlanId != null &&
        !<ProductKind>{
          ProductKind.autoRenewing,
          ProductKind.prepaid,
          ProductKind.installment,
          ProductKind.unknown,
          ProductKind.platformExtension,
        }.contains(kind)) {
      _invalid('base plan product kind');
    }
    if (purchaseOptionId != null &&
        !<ProductKind>{
          ProductKind.consumable,
          ProductKind.nonConsumable,
          ProductKind.rental,
          ProductKind.unknown,
          ProductKind.platformExtension,
        }.contains(kind)) {
      _invalid('purchase option product kind');
    }
  }

  final StoreAppScope store;
  final String sku;
  final ProductKind kind;
  final String? basePlanId;
  final String? purchaseOptionId;

  factory StoreProductRef.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'store',
      'sku',
      'kind',
      'basePlanId',
      'purchaseOptionId',
    });
    return StoreProductRef(
      store: StoreAppScope.fromJson(_map(json['store'], 'store')),
      sku: _string(json['sku'], 'sku'),
      kind: _enum(
        json['kind'],
        ProductKind.values,
        ProductKind.unknown,
        'kind',
      ),
      basePlanId: json['basePlanId'] == null
          ? null
          : _string(json['basePlanId'], 'basePlanId'),
      purchaseOptionId: json['purchaseOptionId'] == null
          ? null
          : _string(json['purchaseOptionId'], 'purchaseOptionId'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'store': store.toJson(),
    'sku': sku,
    'kind': kind.name,
    'basePlanId': basePlanId,
    'purchaseOptionId': purchaseOptionId,
  };

  StoreProductRef copyWith({
    StoreAppScope? store,
    String? sku,
    ProductKind? kind,
    String? basePlanId,
    bool clearBasePlanId = false,
    String? purchaseOptionId,
    bool clearPurchaseOptionId = false,
  }) {
    if (clearBasePlanId && basePlanId != null) _invalid('basePlanId copy');
    if (clearPurchaseOptionId && purchaseOptionId != null)
      _invalid('purchaseOptionId copy');
    return StoreProductRef(
      store: store ?? this.store,
      sku: sku ?? this.sku,
      kind: kind ?? this.kind,
      basePlanId: clearBasePlanId ? null : basePlanId ?? this.basePlanId,
      purchaseOptionId: clearPurchaseOptionId
          ? null
          : purchaseOptionId ?? this.purchaseOptionId,
    );
  }

  /// Catalog selectors are not a transaction identity.
  String get identityKey => _canonical(<String, Object?>{
    'store': store.toJson(),
    'sku': sku,
    'basePlanId': basePlanId,
    'purchaseOptionId': purchaseOptionId,
  });

  /// A missing selector is a wildcard for mapping validation only.
  bool overlaps(StoreProductRef other) =>
      store == other.store &&
      sku == other.sku &&
      (basePlanId == null ||
          other.basePlanId == null ||
          basePlanId == other.basePlanId) &&
      (purchaseOptionId == null ||
          other.purchaseOptionId == null ||
          purchaseOptionId == other.purchaseOptionId);
}
