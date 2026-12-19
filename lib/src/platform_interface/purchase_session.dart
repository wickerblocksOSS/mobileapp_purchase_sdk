import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

import 'apple_catalog.dart';
import 'play_catalog.dart';
import 'lifecycle_client.dart';
import 'wire_protocol.dart';

/// Public API readiness is separate from runtime store/account eligibility.
enum PreviewFeature {
  catalog,
  diagnostics,
  storefrontCountry,
  playFeatureProbe,
  playManagementLink,
  localHistory,
  storeHistory,
  currentOwnership,
  entitlement,
  purchase,
  restore,
  durableEvents,
  delivery,
  adjustment,
  appleManagementSheet,
  billingMessages,
  appTransaction,
  backendVerification,
  alternativeBilling,
  promotionalOffers,
  winBackOffers,
  redemption,
  familySharing,
  preorder,
  rental,
  bundles,
  subscriptions,
  prepaid,
  installment,
  recovery,
}

enum PreviewApiState { exposed, gated, unsupported, notImplemented }

/// Only allowlisted values are exported; no IDs, store country, paths or errors.
final class PreviewDiagnostics {
  const PreviewDiagnostics._(
    this.provider,
    this.storageState,
    this.schemaVersion,
    this.storageReason,
  );
  final StoreProvider provider;
  final String storageState;
  final int? schemaVersion;
  final String? storageReason;
  Map<String, Object?> toJson() => {
    'provider': provider.name,
    'storageState': storageState,
    'schemaVersion': schemaVersion,
    'storageReason': storageReason,
    'purchaseReady': false,
    'accountBound': false,
    'historyCoverage': 'unknown',
    'retentionPolicyApproved': false,
  };
}

/// API implementation capability, not storefront availability or account eligibility.
final class PreviewCapabilities {
  const PreviewCapabilities._(
    this.provider,
    this.typedCommands,
    this.verificationMode,
  );

  /// Validation only. Never indicates authority to execute a store operation.
  final bool typedCommands;
  final VerificationMode verificationMode;
  bool get accountSwitching => typedCommands;
  bool supportsHistorySource(HistorySource source) =>
      typedCommands &&
      switch (source) {
        HistorySource.locallyObserved => true,
        HistorySource.storeVisible => provider == StoreProvider.apple,
        HistorySource.serverAuthoritative =>
          verificationMode != VerificationMode.local,
        HistorySource.unknown => false,
      };
  bool supportsCompletion(CompletionAction action) =>
      typedCommands &&
      (provider == StoreProvider.apple
          ? action == CompletionAction.finish
          : action == CompletionAction.consume ||
                action == CompletionAction.acknowledge);

  bool supportsCommand(PreviewFeature feature, {ProductKind? kind}) {
    if (!typedCommands) return false;
    if (feature == PreviewFeature.purchase)
      return kind == ProductKind.nonConsumable;
    if (kind != null) return false;
    return {
      PreviewFeature.localHistory,
      if (provider == StoreProvider.apple) PreviewFeature.storeHistory,
      PreviewFeature.entitlement,
      PreviewFeature.currentOwnership,
      PreviewFeature.restore,
      PreviewFeature.durableEvents,
      PreviewFeature.delivery,
      PreviewFeature.recovery,
    }.contains(feature);
  }

  final StoreProvider provider;
  bool get catalogApi => true;
  bool get purchaseReady => false;
  bool get accountBound => false;
  bool get durableEvents => false;
  bool get deliveryEnabled => false;

  /// API availability, not a claim of store, account, product or program eligibility.
  PreviewApiState apiState(PreviewFeature feature) {
    switch (feature) {
      case PreviewFeature.catalog:
      case PreviewFeature.diagnostics:
      case PreviewFeature.storefrontCountry:
        return PreviewApiState.exposed;
      case PreviewFeature.playFeatureProbe:
      case PreviewFeature.playManagementLink:
        return provider == StoreProvider.google
            ? PreviewApiState.exposed
            : PreviewApiState.unsupported;
      case PreviewFeature.storeHistory:
        return provider == StoreProvider.google
            ? PreviewApiState.unsupported
            : PreviewApiState.gated;
      case PreviewFeature.appleManagementSheet:
      case PreviewFeature.redemption:
        return provider != StoreProvider.apple
            ? PreviewApiState.unsupported
            : typedCommands
            ? PreviewApiState.exposed
            : PreviewApiState.gated;
      case PreviewFeature.subscriptions:
        return typedCommands &&
                (provider == StoreProvider.apple ||
                    verificationMode != VerificationMode.local)
            ? PreviewApiState.exposed
            : PreviewApiState.gated;
      case PreviewFeature.winBackOffers:
      case PreviewFeature.familySharing:
        return provider == StoreProvider.apple
            ? PreviewApiState.gated
            : PreviewApiState.unsupported;
      case PreviewFeature.prepaid:
      case PreviewFeature.installment:
      case PreviewFeature.bundles:
        return provider == StoreProvider.google
            ? PreviewApiState.gated
            : PreviewApiState.unsupported;
      case PreviewFeature.billingMessages:
        return provider != StoreProvider.google
            ? PreviewApiState.unsupported
            : typedCommands
            ? PreviewApiState.exposed
            : PreviewApiState.gated;
      case PreviewFeature.appTransaction:
      case PreviewFeature.alternativeBilling:
        return PreviewApiState.notImplemented;
      case PreviewFeature.backendVerification:
        return typedCommands && verificationMode != VerificationMode.local
            ? PreviewApiState.exposed
            : PreviewApiState.gated;
      default:
        return PreviewApiState.gated;
    }
  }

  CapabilityStatus get runtimeEligibility => CapabilityStatus.unknown;
  HistoryCoverage get historyCoverage => HistoryCoverage.unknown;
}

/// Typed initialization status. Storage readiness never implies purchase readiness.
final class PreviewStatus {
  const PreviewStatus._(
    this.storageState,
    this.schemaVersion,
    this.storageReason,
  );
  final String storageState;
  final int? schemaVersion;
  final String? storageReason;
  bool get purchaseReady => false;
  factory PreviewStatus.decode(Map<String, Object?> data) {
    if (data['ready'] != false || data['readiness'] != 'blocked') {
      throw WireFailure('transportUnavailable');
    }
    final raw = data['storage'];
    if (raw == null) return const PreviewStatus._('uninitialized', null, null);
    if (raw is! Map<String, Object?>) throw WireFailure('transportUnavailable');
    final state = raw['state'];
    final version = raw['schemaVersion'];
    final reason = raw['reason'];
    if (state is! String ||
        !{'uninitialized', 'ready', 'blocked'}.contains(state) ||
        (state == 'ready'
            ? version is! int || version <= 0 || reason != null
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
            : reason != null)) {
      throw WireFailure('transportUnavailable');
    }
    return PreviewStatus._(state, version as int?, reason as String?);
  }
}

/// Unified, headless purchase session. Account-scoped operations are explicitly
/// gated: a caller-supplied context is not a trusted native account binding.
final class PurchaseSession implements PurchaseReplaySource {
  PurchaseSession(this._client, this.config) {
    if (_client.configHash != config.configHash)
      throw WireFailure('invalidConfiguration');
  }
  final LifecycleClient _client;

  SubscriptionController subscriptions(SubscriptionHost host) {
    final epoch = _client.activeEpoch;
    if (epoch == null) throw WireFailure('notReady');
    return SubscriptionController(
      config,
      host,
      epoch,
      () => _client.activeEpoch == epoch,
    );
  }

  /// Invoke from a user action. The return value requests a status refresh.
  Future<bool> manageAppleSubscriptions() =>
      _client.subscriptionPresentation('manageSubscriptions');
  Future<bool> redeemAppleOfferCode() =>
      _client.subscriptionPresentation('redeemOfferCode');
  Future<bool> showPlayBillingMessages() =>
      _client.subscriptionPresentation('showBillingMessages');

  Uri managePlaySubscription(StoreProductRef product) {
    if (!_client.commandsNegotiated ||
        product.store != config.context.store ||
        !config.products.any((p) => p.storeRefs.contains(product)))
      throw WireFailure('invalidRequest');
    return playSubscriptionManagementUri(product);
  }

  OneTimeAcquisitions acquisitions(AcquisitionHost host) {
    final epoch = _client.activeEpoch;
    if (epoch == null) throw WireFailure("notReady");
    return OneTimeAcquisitions(
      config,
      host,
      epoch,
      () => _client.activeEpoch == epoch,
    );
  }

  int? get backendEpoch => _client.activeEpoch;

  PermanentVerification backendVerification({
    required BackendScope scope,
    required VerificationTransport transport,
    required VerificationJournal journal,
    required int Function() trustedNowMs,
    LocalPurchaseReader? local,
  }) => PermanentVerification(
    config: config,
    scope: scope,
    transport: transport,
    journal: journal,
    trustedNowMs: trustedNowMs,
    local: local,
    isCurrent: () => _client.activeEpoch == scope.toJson()['accountEpoch'],
  );
  final PurchaseSdkConfig config;

  Future<PreviewStatus> initialize() async =>
      PreviewStatus.decode(await _client.initialize());
  Future<PreviewStatus> resume() async =>
      PreviewStatus.decode(await _client.resume());
  Future<void> dispose() => _client.dispose();

  /// Returns an initialized replacement. Supply null to return to guest scope.
  /// Use a fresh opaque context ID, never an account identifier.
  Future<PurchaseSession> switchAccount(
    AccountContext? account, {
    required String contextId,
  }) async {
    final next = config.copyWith(
      context: PurchaseContext(store: config.context.store, account: account),
    );
    return PurchaseSession(await _client.replaceAccount(next, contextId), next);
  }

  Future<PreviewCapabilities> capabilities() async {
    final raw = await _client.previewCapabilities();
    final provider = raw['platform'] == 'ios'
        ? StoreProvider.apple
        : StoreProvider.google;
    if (provider != config.context.store.provider)
      throw WireFailure('contextMismatch');
    return PreviewCapabilities._(
      provider,
      _client.commandsNegotiated,
      config.verificationMode,
    );
  }

  /// On-demand store country (Apple alpha-3; Google alpha-2). Not an account ID.
  Future<String> storefrontCountry() async {
    await capabilities();
    return _client.queryStorefrontCountry();
  }

  Future<PreviewDiagnostics> diagnostics() async {
    final cap = await capabilities();
    final status = await resume();
    return PreviewDiagnostics._(
      cap.provider,
      status.storageState,
      status.schemaVersion,
      status.storageReason,
    );
  }

  void _scope(PurchaseContext context) {
    if (context != config.context) throw WireFailure('contextMismatch');
  }

  List<StoreProductRef> _refs(ProductQuery query) {
    _scope(query.context);
    if (query.productKeys.isEmpty || query.productKeys.length > 8)
      throw WireFailure('invalidRequest');
    final refs = <StoreProductRef>[];
    for (final key in query.productKeys) {
      final candidates = config.products
          .where((p) => p.key == key)
          .expand((p) => p.storeRefs)
          .where((r) => r.store == query.context.store)
          .toList();
      if (candidates.length != 1) throw WireFailure('invalidConfiguration');
      refs.add(candidates.single);
    }
    if (refs.map((r) => r.sku).toSet().length != refs.length)
      throw WireFailure('invalidConfiguration');
    if (query.context.store.provider == StoreProvider.google &&
        refs
                .map((ref) => playSubscriptionKinds.contains(ref.kind))
                .toSet()
                .length >
            1) {
      throw WireFailure('invalidRequest');
    }
    return refs;
  }

  /// Read-only catalog. Query Play subscriptions separately from one-time items. No eligibility or ownership is inferred.
  Future<CatalogResult> queryProducts(
    ProductQuery query, {
    Map<String, String> offerIds = const {},
  }) async {
    final refs = _refs(query);
    if (refs.any(
          (r) => !{
            ProductKind.consumable,
            ProductKind.nonConsumable,
            ProductKind.rental,
            ProductKind.nonRenewing,
            ...playSubscriptionKinds,
          }.contains(r.kind),
        ) ||
        config.products.any(
          (p) =>
              query.productKeys.contains(p.key) &&
              !{
                ProductKind.consumable,
                ProductKind.nonConsumable,
                ProductKind.rental,
                ProductKind.nonRenewing,
                ...playSubscriptionKinds,
              }.contains(p.kind),
        )) {
      throw WireFailure('unsupported');
    }
    final cap = await capabilities();
    final bySku = {for (final ref in refs) ref.sku: ref};
    final products = <CatalogProduct>[];
    final issues = <CatalogIssue>[];
    final missing = <StoreProductRef>[];
    final unfetched = <StoreProductRef>[];
    // Timestamp describes local observation, not trusted verification time.
    final observed = DateTime.now().toUtc();
    void add(
      String sku,
      String title,
      String description,
      Money price,
      String selection, {
      String? storefront,
      String? offerId,
      String? rentalPeriod,
      String? rentalExpirationPeriod,
      List<PricingPhase>? phases,
      SubscriptionTerms? subscriptionTerms,
      bool? familyShareable,
      int? preorderReleaseAt,
      int? preorderPresaleEndAt,
    }) {
      final ref = bySku[sku]!;
      products.add(
        CatalogProduct(
          ref: ref,
          title: title,
          description: description,
          storefront: storefront,
          familyShareable: familyShareable,
          observedAt: observed,
          offers: [
            CatalogOffer(
              product: ref,
              kind: preorderReleaseAt != null
                  ? OfferKind.preorder
                  : ref.kind == ProductKind.prepaid
                  ? OfferKind.prepaid
                  : ref.kind == ProductKind.installment
                  ? OfferKind.installment
                  : rentalPeriod != null
                  ? OfferKind.rental
                  : offerId != null
                  ? OfferKind.promotional
                  : OfferKind.standard,
              offerId: offerId,
              rentalTerms: rentalPeriod == null
                  ? null
                  : RentalTerms(
                      rentalPeriod: rentalPeriod,
                      rentalExpirationPeriod: rentalExpirationPeriod,
                    ),
              selectionFingerprint: selection,
              observedAt: observed,
              eligibility: CapabilityStatus.unknown,
              preorderReleaseAt: preorderReleaseAt,
              preorderPresaleEndAt: preorderPresaleEndAt,
              subscriptionTerms: subscriptionTerms,
              pricingPhases:
                  phases ??
                  [
                    PricingPhase(
                      price: price,
                      recurrence: PricingRecurrence.nonRecurring,
                    ),
                  ],
            ),
          ],
        ),
      );
    }

    void issue(String sku, String reason) {
      final ref = bySku[sku]!;
      issues.add(
        CatalogIssue(
          product: ref,
          error: SdkError(
            code: SdkErrorCode.storeUnavailable,
            reasonCode: reason,
            retryable: reason == 'unfetched',
          ),
        ),
      );
      if (reason == 'missing') missing.add(ref);
      if (reason == 'unfetched') unfetched.add(ref);
    }

    if (cap.provider == StoreProvider.apple) {
      if (refs.any(
            (r) => !{
              ProductKind.consumable,
              ProductKind.nonConsumable,
              ProductKind.autoRenewing,
              ProductKind.nonRenewing,
            }.contains(r.kind),
          ) ||
          offerIds.isNotEmpty ||
          config.products.any(
            (p) =>
                query.productKeys.contains(p.key) &&
                p.kind == ProductKind.rental,
          ))
        throw WireFailure('unsupported');
      final result = await _client.queryAppleCatalog(refs);
      for (final p in result.products) {
        add(
          p.sku,
          p.title,
          p.description,
          p.price,
          p.selectionId,
          storefront: result.storefront,
          familyShareable: p.familyShareable,
          phases: p.period == null
              ? null
              : [
                  PricingPhase(
                    price: p.price,
                    billingPeriod: p.period,
                    recurrence: PricingRecurrence.infiniteRecurring,
                  ),
                ],
          subscriptionTerms: p.period == null
              ? null
              : SubscriptionTerms(billingPeriod: p.period),
        );
      }
      for (final entry in result.issues.entries) {
        issue(entry.key, entry.value.name);
      }
    } else {
      final result = await _client.queryPlayCatalog(refs, offerIds: offerIds);
      for (final p in result.products) {
        add(
          p.sku,
          p.title,
          p.description,
          p.price,
          p.selectionId,
          offerId: p.offerId,
          rentalPeriod: p.rentalPeriod,
          rentalExpirationPeriod: p.rentalExpirationPeriod,
          preorderReleaseAt: p.preorderReleaseAt,
          preorderPresaleEndAt: p.preorderPresaleEndAt,
          phases: p.pricingPhases.isEmpty ? null : p.pricingPhases,
          subscriptionTerms: p.requiresServerLifecycle
              ? SubscriptionTerms(
                  billingPeriod: p.pricingPhases.last.billingPeriod,
                  commitmentPayments: p.commitmentPayments,
                  subsequentCommitmentPayments: p.subsequentCommitmentPayments,
                )
              : null,
        );
      }
      for (final entry in result.issues.entries) {
        issue(entry.key, entry.value.kind.name);
      }
    }
    return CatalogResult(
      context: query.context,
      products: products,
      issues: issues,
      missing: missing,
      unfetched: unfetched,
      observedAt: observed,
    );
  }

  // Typed platform-specific catalog extension access, still bound to the same session.
  Future<AppleCatalogResult> queryAppleCatalog(ProductQuery query) async {
    final refs = _refs(query);
    if ((await capabilities()).provider != StoreProvider.apple)
      throw WireFailure('unsupported');
    return _client.queryAppleCatalog(refs);
  }

  Future<PlayCatalogResult> queryPlayCatalog(
    ProductQuery query, {
    Map<String, String> offerIds = const {},
  }) async {
    final refs = _refs(query);
    if ((await capabilities()).provider != StoreProvider.google)
      throw WireFailure('unsupported');
    return _client.queryPlayCatalog(refs, offerIds: offerIds);
  }

  Future<PlayCapabilityReport> queryPlayCapabilities() async {
    if ((await capabilities()).provider != StoreProvider.google)
      throw WireFailure('unsupported');
    return _client.queryPlayCapabilities();
  }

  Map<String, Object?> _productFields(StoreProductRef product) => {
    'sku': product.sku,
    'kind': product.kind.name,
    if (product.basePlanId != null) 'basePlanId': product.basePlanId,
    if (product.purchaseOptionId != null)
      'purchaseOptionId': product.purchaseOptionId,
  };

  Future<CheckoutSnapshot> purchase(PurchaseRequest request) async {
    _scope(request.context);
    if (request.configRevision != config.revision ||
        request.quantity != 1 ||
        request.product.kind != ProductKind.nonConsumable ||
        !config.products.any(
          (p) =>
              p.key == request.productKey &&
              p.kind == ProductKind.nonConsumable &&
              p.storeRefs.contains(request.product),
        )) {
      throw WireFailure('invalidRequest');
    }
    final definition = config.products.firstWhere(
      (p) => p.key == request.productKey,
    );
    if (_client.commandsNegotiated &&
        config.verificationMode == VerificationMode.local &&
        (definition.deliveryPolicy != DeliveryPolicy.sdkManaged ||
            definition.entitlementKeys.isEmpty)) {
      throw WireFailure('unsupported');
    }
    final execute = config.context.store.provider == StoreProvider.google
        ? _client.playOperation
        : _client.appleOperation;
    final result = await execute(
      'purchase',
      operationId: request.operationId,
      fields: {
        ..._productFields(request.product),
        'productKey': request.productKey,
        'selection': request.selectionFingerprint,
        'quantity': request.quantity,
      },
    );
    return CheckoutSnapshot(
      context: request.context,
      operationId: request.operationId,
      attemptId: result['attemptId'] as String,
      error: result['alreadyOwned'] == true
          ? SdkError(
              code: SdkErrorCode.operationConflict,
              reasonCode: 'itemAlreadyOwned',
              retryable: false,
              operationId: request.operationId,
            )
          : null,
      state: CheckoutState.values.byName(result['state'] as String),
      revision: result['ledgerRevision'] as int,
      observedAt: DateTime.fromMillisecondsSinceEpoch(
        result['observedAtMs'] as int,
        isUtc: true,
      ),
    );
  }

  Future<EntitlementSnapshot> queryEntitlement(String key) async {
    if (!config.entitlements.any((e) => e.key == key))
      throw WireFailure('invalidRequest');
    return _client.requestGated('queryEntitlement', fields: {'key': key});
  }

  Future<PlayOwnershipSnapshot> queryOwnership(StoreProductRef product) async {
    if (product.store != config.context.store ||
        !config.products.any((p) => p.storeRefs.contains(product))) {
      throw WireFailure('invalidRequest');
    }
    if (config.context.store.provider != StoreProvider.google ||
        product.kind != ProductKind.nonConsumable) {
      return _client.requestGated(
        'queryOwnership',
        fields: _productFields(product),
      );
    }
    return _playRead('queryOwnership', product);
  }

  Future<TransactionPage> history(HistoryQuery query) async {
    _scope(query.context);
    if (_client.commandsNegotiated &&
        query.source == HistorySource.serverAuthoritative &&
        config.verificationMode == VerificationMode.local)
      throw WireFailure('unsupported');
    if (query.source == HistorySource.storeVisible &&
        config.context.store.provider == StoreProvider.google)
      throw WireFailure('unsupported');
    return _client.requestGated(
      'queryHistory',
      fields: {
        'source': query.source.name,
        'limit': query.limit,
        if (query.cursor != null) 'cursor': query.cursor,
        if (query.snapshotRevision != null)
          'snapshotRevision': query.snapshotRevision,
      },
    );
  }

  Future<Never> ledgerSnapshot() => _client.requestGated('ledgerSnapshot');
  @override
  Future<PurchaseReplayPage> replay(
    ReplayCursor cursor, {
    required int limit,
  }) async {
    if (cursor.contextId != _client.contextId ||
        cursor.revision < 0 ||
        cursor.revision > wireMaxInteger ||
        limit < 1 ||
        limit > 32)
      throw WireFailure('invalidRequest');
    return _client.requestGated(
      'replayEvents',
      fields: {
        'ledgerId': cursor.ledgerId,
        'revision': cursor.revision,
        if (cursor.eventId != null) 'eventId': cursor.eventId,
        'limit': limit,
      },
    );
  }

  Stream<PurchaseReplayPage> events(ReplayCursor cursor, {int limit = 32}) =>
      replayCommitted(this, cursor, limit: limit);

  /// Explicit user action. StoreKit may prompt for credentials.
  Future<void> restorePurchases() async {
    if (config.context.store.provider == StoreProvider.google) {
      await _playRead('restorePurchases');
    } else {
      await appleRecovery(synchronize: true);
    }
  }

  /// Returns positive verified observations only. An absent key does not prove revocation.
  Future<AppleRecoverySnapshot> appleRecovery({
    bool synchronize = false,
  }) async {
    final result = await _client.appleOperation(
      synchronize ? 'restorePurchases' : 'recoverPurchases',
    );
    final keys = List<String>.unmodifiable(result['productKeys'] as List);
    if (keys.any(
      (key) => !config.products.any(
        (p) =>
            p.key == key &&
            p.kind == ProductKind.nonConsumable &&
            p.deliveryPolicy == DeliveryPolicy.sdkManaged &&
            p.entitlementKeys.isNotEmpty &&
            p.storeRefs.any((r) => r.store == config.context.store),
      ),
    )) {
      throw WireFailure('transportUnavailable');
    }
    return AppleRecoverySnapshot._(
      keys,
      result['ledgerRevision'] as int,
      result['rejected'] as int,
      result['truncated'] as bool,
    );
  }

  /// Fresh positive observations only. Missing products are not proof of refund.
  Future<PlayOwnershipSnapshot> playOwnership() =>
      _playRead('refreshPurchases');

  Future<PlayOwnershipSnapshot> _playRead(
    String method, [
    StoreProductRef? ref,
  ]) async {
    final result = await _client.playOperation(
      method,
      fields: ref == null ? const {} : _productFields(ref),
    );
    final keys = List<String>.unmodifiable(result['productKeys'] as List);
    if (keys.any(
      (key) => !config.products.any(
        (p) =>
            p.key == key &&
            p.kind == ProductKind.nonConsumable &&
            p.deliveryPolicy == DeliveryPolicy.sdkManaged &&
            p.entitlementKeys.isNotEmpty &&
            p.storeRefs.any(
              (r) =>
                  r.store == config.context.store && (ref == null || ref == r),
            ),
      ),
    )) {
      throw WireFailure('transportUnavailable');
    }
    return PlayOwnershipSnapshot._(
      keys,
      result['ledgerRevision'] as int,
      result['pending'] as int,
      result['awaitingAcknowledgement'] as int,
      result['rejected'] as int,
      result['truncated'] as bool,
    );
  }

  Future<void> refresh() async {
    await playOwnership();
  }

  Future<void> reconcile() => _client.requestGated('reconcile');
  Future<void> recover() async {
    if (config.context.store.provider == StoreProvider.google) {
      await _playRead('recoverPurchases');
    } else {
      await appleRecovery();
    }
  }

  Future<void> rebuild() => _client.requestGated('rebuildEntitlements');
  Future<List<DeliveryRecord>> pendingDeliveries({int limit = 32}) async {
    if (limit < 1 || limit > 100) throw WireFailure('invalidRequest');
    return _client.requestGated('pendingDeliveries', fields: {'limit': limit});
  }

  Future<DeliveryRecord> confirmDelivery(
    DeliveryConfirmation confirmation,
  ) async {
    _scope(confirmation.context);
    return _client.requestGated(
      'confirmDelivery',
      operationId: confirmation.operationId,
      fields: {
        'deliveryId': confirmation.deliveryId,
        'idempotencyKey': confirmation.idempotencyKey,
        'confirmationRef': confirmation.confirmationRef,
        'expectedRevision': confirmation.expectedRevision,
      },
    );
  }

  Future<TransactionSnapshot> completePurchase(
    CompletionRequest request,
  ) async {
    _scope(request.context);
    if (_client.commandsNegotiated &&
        (config.context.store.provider == StoreProvider.apple) !=
            (request.action == CompletionAction.finish))
      throw WireFailure('unsupported');
    return _client.requestGated(
      'completePurchase',
      operationId: request.operationId,
      fields: {
        'transactionRef': request.transactionRef,
        'action': request.action.name,
        'expectedRevision': request.expectedRevision,
      },
    );
  }
}

final class AppleRecoverySnapshot {
  const AppleRecoverySnapshot._(
    this.productKeys,
    this.revision,
    this.rejected,
    this.truncated,
  );
  final List<String> productKeys;
  final int revision;
  final int rejected;
  final bool truncated;
}

final class PlayOwnershipSnapshot {
  const PlayOwnershipSnapshot._(
    this.productKeys,
    this.revision,
    this.pending,
    this.awaitingAcknowledgement,
    this.rejected,
    this.truncated,
  );
  final List<String> productKeys;
  final int revision, pending, awaitingAcknowledgement, rejected;
  final bool truncated;
}
