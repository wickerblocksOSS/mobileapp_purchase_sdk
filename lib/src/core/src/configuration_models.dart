part of 'domain_models.dart';

final class EntitlementDefinition extends SdkValue {
  EntitlementDefinition({required this.key}) {
    _id(key, 'key');
  }

  final String key;

  factory EntitlementDefinition.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'key'});
    return EntitlementDefinition(key: _string(json['key'], 'key'));
  }

  @override
  JsonMap toJson() => <String, Object?>{'key': key};

  EntitlementDefinition copyWith({String? key}) {
    return EntitlementDefinition(key: key ?? this.key);
  }
}

final class ProductDefinition extends SdkValue {
  ProductDefinition({
    required this.key,
    required this.kind,
    required List<StoreProductRef> storeRefs,
    required this.deliveryPolicy,
    required List<String> entitlementKeys,
    this.fixedTermSeconds,
  }) : storeRefs = _freeze(storeRefs, key: (value) => value.identityKey),
       entitlementKeys = _freeze(entitlementKeys, key: (value) => value) {
    _id(key, 'key');
    if (fixedTermSeconds case final value?)
      _quantity(value, 'fixedTermSeconds');
    _known(kind, 'configured product kind');
    _known(deliveryPolicy, 'configured delivery policy');
    if (storeRefs.isEmpty) _invalid('storeRefs');
    _unique(storeRefs.map((ref) => ref.identityKey), 'storeRefs');
    _unique(entitlementKeys, 'entitlementKeys');
    for (final key in entitlementKeys) {
      _id(key, 'entitlement key');
    }
    for (final ref in storeRefs) {
      _known(ref.store.provider, 'configured provider');
      _known(ref.store.environment, 'configured environment');
      _known(ref.kind, 'configured store kind');
      if (ref.kind != kind &&
          !(kind == ProductKind.rental &&
              ref.store.provider == StoreProvider.apple &&
              (ref.kind == ProductKind.consumable ||
                  ref.kind == ProductKind.nonConsumable))) {
        _invalid('logical/store kind mismatch');
      }
    }
    if (kind == ProductKind.consumable &&
        (deliveryPolicy == DeliveryPolicy.sdkManaged ||
            entitlementKeys.isNotEmpty)) {
      _invalid('consumable delivery');
    }
    if (deliveryPolicy == DeliveryPolicy.sdkManaged &&
        entitlementKeys.isEmpty) {
      _invalid('SDK managed entitlement mapping');
    }
    if (kind == ProductKind.nonRenewing && fixedTermSeconds == null) {
      _invalid('non-renewing duration');
    }
    if (kind == ProductKind.rental &&
        storeRefs.any((ref) => ref.store.provider == StoreProvider.apple) &&
        fixedTermSeconds == null) {
      _invalid('app-managed rental duration');
    }
    if (fixedTermSeconds != null &&
        kind != ProductKind.nonRenewing &&
        kind != ProductKind.rental) {
      _invalid('fixedTermSeconds');
    }
  }

  final String key;
  final ProductKind kind;
  final List<StoreProductRef> storeRefs;
  final DeliveryPolicy deliveryPolicy;
  final List<String> entitlementKeys;
  final int? fixedTermSeconds;

  factory ProductDefinition.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'key',
      'kind',
      'storeRefs',
      'deliveryPolicy',
      'entitlementKeys',
      'fixedTermSeconds',
    });
    return ProductDefinition(
      key: _string(json['key'], 'key'),
      kind: _enum(
        json['kind'],
        ProductKind.values,
        ProductKind.unknown,
        'kind',
      ),
      storeRefs: _list<StoreProductRef>(
        json['storeRefs'],
        'storeRefs',
        (value) => StoreProductRef.fromJson(_map(value, 'storeRefs')),
      ),
      deliveryPolicy: _enum(
        json['deliveryPolicy'],
        DeliveryPolicy.values,
        DeliveryPolicy.unknown,
        'deliveryPolicy',
      ),
      entitlementKeys: _list<String>(
        json['entitlementKeys'],
        'entitlementKeys',
        (value) => _string(value, 'entitlementKeys'),
      ),
      fixedTermSeconds: json['fixedTermSeconds'] == null
          ? null
          : _integer(json['fixedTermSeconds'], 'fixedTermSeconds'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'key': key,
    'kind': kind.name,
    'storeRefs': storeRefs
        .map((value) => value.toJson())
        .toList(growable: false),
    'deliveryPolicy': deliveryPolicy.name,
    'entitlementKeys': entitlementKeys,
    'fixedTermSeconds': fixedTermSeconds,
  };

  ProductDefinition copyWith({
    String? key,
    ProductKind? kind,
    List<StoreProductRef>? storeRefs,
    DeliveryPolicy? deliveryPolicy,
    List<String>? entitlementKeys,
    int? fixedTermSeconds,
    bool clearFixedTermSeconds = false,
  }) {
    if (clearFixedTermSeconds && fixedTermSeconds != null)
      _invalid('fixedTermSeconds copy');
    return ProductDefinition(
      key: key ?? this.key,
      kind: kind ?? this.kind,
      storeRefs: storeRefs ?? this.storeRefs,
      deliveryPolicy: deliveryPolicy ?? this.deliveryPolicy,
      entitlementKeys: entitlementKeys ?? this.entitlementKeys,
      fixedTermSeconds: clearFixedTermSeconds
          ? null
          : fixedTermSeconds ?? this.fixedTermSeconds,
    );
  }
}

final class RetryPolicy extends SdkValue {
  RetryPolicy({
    required this.maxAttempts,
    required this.initialDelaySeconds,
    required this.maxDelaySeconds,
  }) {
    _quantity(maxAttempts, 'maxAttempts');
    _quantity(initialDelaySeconds, 'initialDelaySeconds');
    _quantity(maxDelaySeconds, 'maxDelaySeconds');
    if (maxAttempts > 100 ||
        initialDelaySeconds > maxDelaySeconds ||
        maxDelaySeconds > 604800)
      _invalid('retry bounds');
  }

  final int maxAttempts;
  final int initialDelaySeconds;
  final int maxDelaySeconds;

  factory RetryPolicy.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'maxAttempts',
      'initialDelaySeconds',
      'maxDelaySeconds',
    });
    return RetryPolicy(
      maxAttempts: _integer(json['maxAttempts'], 'maxAttempts'),
      initialDelaySeconds: _integer(
        json['initialDelaySeconds'],
        'initialDelaySeconds',
      ),
      maxDelaySeconds: _integer(json['maxDelaySeconds'], 'maxDelaySeconds'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'maxAttempts': maxAttempts,
    'initialDelaySeconds': initialDelaySeconds,
    'maxDelaySeconds': maxDelaySeconds,
  };

  RetryPolicy copyWith({
    int? maxAttempts,
    int? initialDelaySeconds,
    int? maxDelaySeconds,
  }) {
    return RetryPolicy(
      maxAttempts: maxAttempts ?? this.maxAttempts,
      initialDelaySeconds: initialDelaySeconds ?? this.initialDelaySeconds,
      maxDelaySeconds: maxDelaySeconds ?? this.maxDelaySeconds,
    );
  }
}

final class DiagnosticsPolicy extends SdkValue {
  DiagnosticsPolicy({
    required this.maxRecords,
    required this.retentionSeconds,
  }) {
    _quantity(maxRecords, 'maxRecords');
    _quantity(retentionSeconds, 'retentionSeconds');
    if (maxRecords > 100000 || retentionSeconds > 31536000) {
      _invalid('diagnostic bounds');
    }
  }

  final int maxRecords;
  final int retentionSeconds;

  factory DiagnosticsPolicy.fromJson(JsonMap json) {
    _checkKeys(json, <String>{'maxRecords', 'retentionSeconds'});
    return DiagnosticsPolicy(
      maxRecords: _integer(json['maxRecords'], 'maxRecords'),
      retentionSeconds: _integer(json['retentionSeconds'], 'retentionSeconds'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'maxRecords': maxRecords,
    'retentionSeconds': retentionSeconds,
  };

  DiagnosticsPolicy copyWith({int? maxRecords, int? retentionSeconds}) {
    return DiagnosticsPolicy(
      maxRecords: maxRecords ?? this.maxRecords,
      retentionSeconds: retentionSeconds ?? this.retentionSeconds,
    );
  }
}

/// Describes candidate policies only. Constructing a config does not initialize or authorize the engine.
final class PurchaseSdkConfig extends SdkValue {
  PurchaseSdkConfig({
    required this.contractVersion,
    required this.revision,
    required this.applicationNamespace,
    required this.context,
    required List<StoreAppScope> storeScopes,
    required List<ProductDefinition> products,
    required List<EntitlementDefinition> entitlements,
    required this.verificationMode,
    required this.offlinePolicy,
    required this.mappingMode,
    required this.databasePolicy,
    required this.evidencePolicy,
    required this.retryPolicy,
    required this.diagnosticsPolicy,
    this.backendContractRef,
    this.maxOfflineSeconds,
  }) : storeScopes = _freeze(storeScopes, key: (value) => value.identityKey),
       products = _freeze(products, key: (value) => value.key),
       entitlements = _freeze(entitlements, key: (value) => value.key) {
    _revision(revision, 'revision');
    _id(applicationNamespace, 'applicationNamespace');
    if (backendContractRef case final value?) _id(value, 'backendContractRef');
    if (maxOfflineSeconds case final value?)
      _quantity(value, 'maxOfflineSeconds');
    if (contractVersion != 1) _invalid('contractVersion');
    _known(verificationMode, 'verificationMode');
    _known(offlinePolicy, 'offlinePolicy');
    _known(mappingMode, 'mappingMode');
    _known(databasePolicy, 'databasePolicy');
    _known(evidencePolicy, 'evidencePolicy');
    if (storeScopes.isEmpty || !storeScopes.contains(context.store)) {
      _invalid('active context');
    }
    _unique(storeScopes.map((scope) => scope.identityKey), 'store scopes');
    for (final scope in storeScopes) {
      _known(scope.provider, 'store provider');
      _known(scope.environment, 'store environment');
    }
    if ((verificationMode == VerificationMode.local) !=
        (backendContractRef == null))
      _invalid('backend contract reference');
    if ((offlinePolicy == OfflinePolicy.boundedTerm) !=
        (maxOfflineSeconds != null))
      _invalid('offline bound');
    _unique(products.map((product) => product.key), 'product keys');
    _unique(
      entitlements.map((entitlement) => entitlement.key),
      'entitlement keys',
    );
    if (mappingMode == EntitlementMappingMode.disabled &&
        entitlements.isNotEmpty) {
      _invalid('disabled entitlement mappings');
    }
    final keys = entitlements.map((entitlement) => entitlement.key).toSet();
    final scopes = storeScopes.toSet();
    final selectors = <String, Set<String>>{};
    final selectorKinds = <String, String>{};
    var refCount = 0;
    for (final product in products) {
      if (!keys.containsAll(product.entitlementKeys))
        _invalid('unknown entitlement');
      if (product.deliveryPolicy == DeliveryPolicy.backendConfirmed &&
          verificationMode == VerificationMode.local)
        _invalid('backend delivery');
      for (final ref in product.storeRefs) {
        if (++refCount > 10000) _invalid('configured reference limit');
        if (!scopes.contains(ref.store)) _invalid('product store scope');
        final group = _canonical(<String, Object?>{
          'store': ref.store.toJson(),
          'sku': ref.sku,
        });
        final selector = ref.basePlanId ?? ref.purchaseOptionId;
        final selectorKind = ref.basePlanId != null
            ? 'plan'
            : ref.purchaseOptionId != null
            ? 'option'
            : 'wildcard';
        final seen = selectors.putIfAbsent(group, () => <String>{});
        if (seen.isNotEmpty &&
            (selector == null ||
                selectorKinds[group] != selectorKind ||
                seen.contains(selector))) {
          _invalid('ambiguous product mapping');
        }
        selectorKinds[group] = selectorKind;
        seen.add(selector ?? '*');
      }
    }
  }

  final int contractVersion;
  final int revision;
  final String applicationNamespace;
  final PurchaseContext context;
  final List<StoreAppScope> storeScopes;
  final List<ProductDefinition> products;
  final List<EntitlementDefinition> entitlements;
  final VerificationMode verificationMode;
  final OfflinePolicy offlinePolicy;
  final EntitlementMappingMode mappingMode;
  final DatabaseLocationPolicy databasePolicy;
  final EvidencePolicy evidencePolicy;
  final RetryPolicy retryPolicy;
  final DiagnosticsPolicy diagnosticsPolicy;
  final String? backendContractRef;
  final int? maxOfflineSeconds;

  factory PurchaseSdkConfig.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'contractVersion',
      'revision',
      'applicationNamespace',
      'context',
      'storeScopes',
      'products',
      'entitlements',
      'verificationMode',
      'offlinePolicy',
      'mappingMode',
      'databasePolicy',
      'evidencePolicy',
      'retryPolicy',
      'diagnosticsPolicy',
      'backendContractRef',
      'maxOfflineSeconds',
    });
    return PurchaseSdkConfig(
      contractVersion: _integer(json['contractVersion'], 'contractVersion'),
      revision: _integer(json['revision'], 'revision'),
      applicationNamespace: _string(
        json['applicationNamespace'],
        'applicationNamespace',
      ),
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      storeScopes: _list<StoreAppScope>(
        json['storeScopes'],
        'storeScopes',
        (value) => StoreAppScope.fromJson(_map(value, 'storeScopes')),
      ),
      products: _list<ProductDefinition>(
        json['products'],
        'products',
        (value) => ProductDefinition.fromJson(_map(value, 'products')),
      ),
      entitlements: _list<EntitlementDefinition>(
        json['entitlements'],
        'entitlements',
        (value) => EntitlementDefinition.fromJson(_map(value, 'entitlements')),
      ),
      verificationMode: _enum(
        json['verificationMode'],
        VerificationMode.values,
        VerificationMode.unknown,
        'verificationMode',
      ),
      offlinePolicy: _enum(
        json['offlinePolicy'],
        OfflinePolicy.values,
        OfflinePolicy.unknown,
        'offlinePolicy',
      ),
      mappingMode: _enum(
        json['mappingMode'],
        EntitlementMappingMode.values,
        EntitlementMappingMode.unknown,
        'mappingMode',
      ),
      databasePolicy: _enum(
        json['databasePolicy'],
        DatabaseLocationPolicy.values,
        DatabaseLocationPolicy.unknown,
        'databasePolicy',
      ),
      evidencePolicy: _enum(
        json['evidencePolicy'],
        EvidencePolicy.values,
        EvidencePolicy.unknown,
        'evidencePolicy',
      ),
      retryPolicy: RetryPolicy.fromJson(
        _map(json['retryPolicy'], 'retryPolicy'),
      ),
      diagnosticsPolicy: DiagnosticsPolicy.fromJson(
        _map(json['diagnosticsPolicy'], 'diagnosticsPolicy'),
      ),
      backendContractRef: json['backendContractRef'] == null
          ? null
          : _string(json['backendContractRef'], 'backendContractRef'),
      maxOfflineSeconds: json['maxOfflineSeconds'] == null
          ? null
          : _integer(json['maxOfflineSeconds'], 'maxOfflineSeconds'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'contractVersion': contractVersion,
    'revision': revision,
    'applicationNamespace': applicationNamespace,
    'context': context.toJson(),
    'storeScopes': storeScopes
        .map((value) => value.toJson())
        .toList(growable: false),
    'products': products.map((value) => value.toJson()).toList(growable: false),
    'entitlements': entitlements
        .map((value) => value.toJson())
        .toList(growable: false),
    'verificationMode': verificationMode.name,
    'offlinePolicy': offlinePolicy.name,
    'mappingMode': mappingMode.name,
    'databasePolicy': databasePolicy.name,
    'evidencePolicy': evidencePolicy.name,
    'retryPolicy': retryPolicy.toJson(),
    'diagnosticsPolicy': diagnosticsPolicy.toJson(),
    'backendContractRef': backendContractRef,
    'maxOfflineSeconds': maxOfflineSeconds,
  };

  PurchaseSdkConfig copyWith({
    int? contractVersion,
    int? revision,
    String? applicationNamespace,
    PurchaseContext? context,
    List<StoreAppScope>? storeScopes,
    List<ProductDefinition>? products,
    List<EntitlementDefinition>? entitlements,
    VerificationMode? verificationMode,
    OfflinePolicy? offlinePolicy,
    EntitlementMappingMode? mappingMode,
    DatabaseLocationPolicy? databasePolicy,
    EvidencePolicy? evidencePolicy,
    RetryPolicy? retryPolicy,
    DiagnosticsPolicy? diagnosticsPolicy,
    String? backendContractRef,
    bool clearBackendContractRef = false,
    int? maxOfflineSeconds,
    bool clearMaxOfflineSeconds = false,
  }) {
    if (clearBackendContractRef && backendContractRef != null)
      _invalid('backendContractRef copy');
    if (clearMaxOfflineSeconds && maxOfflineSeconds != null)
      _invalid('maxOfflineSeconds copy');
    return PurchaseSdkConfig(
      contractVersion: contractVersion ?? this.contractVersion,
      revision: revision ?? this.revision,
      applicationNamespace: applicationNamespace ?? this.applicationNamespace,
      context: context ?? this.context,
      storeScopes: storeScopes ?? this.storeScopes,
      products: products ?? this.products,
      entitlements: entitlements ?? this.entitlements,
      verificationMode: verificationMode ?? this.verificationMode,
      offlinePolicy: offlinePolicy ?? this.offlinePolicy,
      mappingMode: mappingMode ?? this.mappingMode,
      databasePolicy: databasePolicy ?? this.databasePolicy,
      evidencePolicy: evidencePolicy ?? this.evidencePolicy,
      retryPolicy: retryPolicy ?? this.retryPolicy,
      diagnosticsPolicy: diagnosticsPolicy ?? this.diagnosticsPolicy,
      backendContractRef: clearBackendContractRef
          ? null
          : backendContractRef ?? this.backendContractRef,
      maxOfflineSeconds: clearMaxOfflineSeconds
          ? null
          : maxOfflineSeconds ?? this.maxOfflineSeconds,
    );
  }

  /// Process configuration independent of the active account. The store,
  /// environment, revision, product definitions and policies remain pinned.
  String get installationHash =>
      copyWith(context: PurchaseContext(store: context.store)).configHash;

  /// Draft canonical fingerprint, including revision and all policy fields.
  /// Not authentication, a signature, or a database encryption key.
  String get configHash =>
      'psdk-config-v1:${sha256.convert(utf8.encode(_canonical(toJson())))}';
}
