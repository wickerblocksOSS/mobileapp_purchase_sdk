import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobileapp_purchase_sdk/mobileapp_purchase_sdk.dart';
import 'package:mobileapp_purchase_sdk/src/platform_interface/mobileapp_purchase_sdk_platform_interface.dart';

PurchaseSdkConfig configFor(StoreProvider provider) {
  final store = StoreAppScope(
    provider: provider,
    appId: 'dev.example.preview',
    environment: StoreEnvironment.test,
  );
  return PurchaseSdkConfig(
    contractVersion: 1,
    revision: 1,
    applicationNamespace: 'example.preview',
    context: PurchaseContext(store: store),
    storeScopes: [store],
    products: [
      for (final key in ['lifetime', 'supporter'])
        ProductDefinition(
          key: key,
          kind: ProductKind.nonConsumable,
          storeRefs: [
            StoreProductRef(
              store: store,
              sku: key,
              kind: ProductKind.nonConsumable,
              purchaseOptionId: provider == StoreProvider.google ? 'buy' : null,
            ),
          ],
          deliveryPolicy: key == 'lifetime'
              ? DeliveryPolicy.sdkManaged
              : DeliveryPolicy.applicationConfirmed,
          entitlementKeys: ['premium'],
        ),
    ],
    entitlements: [EntitlementDefinition(key: 'premium')],
    verificationMode: VerificationMode.local,
    offlinePolicy: OfflinePolicy.requireFresh,
    mappingMode: EntitlementMappingMode.optionalMappings,
    databasePolicy: DatabaseLocationPolicy.managedPrivate,
    evidencePolicy: EvidencePolicy.nativeProtected,
    retryPolicy: RetryPolicy(
      maxAttempts: 3,
      initialDelaySeconds: 10,
      maxDelaySeconds: 60,
    ),
    diagnosticsPolicy: DiagnosticsPolicy(
      maxRecords: 100,
      retentionSeconds: 86400,
    ),
  );
}

class PreviewFake extends StorePurchasesPlatform {
  PreviewFake(this.provider);
  final StoreProvider provider;
  final requests = <WireRequest>[];
  bool typed = false;
  bool repeatEpoch = false;
  bool failClose = false;
  int epoch = 0;
  Completer<void>? resumeWait;
  final resumed = Completer<void>();
  bool malformedCapability = false;
  String? storeState;
  bool forgedSuccess = false;
  bool changedPrice = false;
  String? rentalExpiry;
  bool omitProduct = false;
  bool failTransport = false;
  String get platform => provider == StoreProvider.apple ? 'ios' : 'android';
  @override
  Future<ScaffoldStatus> scaffoldStatus() async => ScaffoldStatus.notReady;
  @override
  Future<WireReply> send(WireRequest r) async {
    requests.add(r);
    if (r.method == 'openSession' && !repeatEpoch) epoch++;
    if (r.method == 'abandonSession' && failClose)
      return WireReply.failure(r.requestId, WireFailure('timeout'));
    if (r.method == 'resume' && resumeWait != null) {
      resumed.complete();
      await resumeWait!.future;
    }
    if (failTransport)
      return WireReply.failure(
        r.requestId,
        WireFailure('transportUnavailable'),
      );
    final Map<String, Object?> result;
    switch (r.method) {
      case 'negotiate':
        result = {
          'major': 1,
          'minor': 0,
          'platform': platform,
          'ready': false,
          'capabilities': [if (typed) 'commandsV1'],
        };
        break;
      case 'openSession':
      case 'initialize':
      case 'resume':
        result = {
          'sessionId': typed ? 'session-$epoch' : 'session',
          'contextId': r.contextId,
          'epoch': typed ? epoch : 1,
          'ready': false,
          'readiness': 'blocked',
          'storage': {'state': 'ready', 'schemaVersion': 8, 'reason': null},
        };
        break;
      case 'manageSubscriptions':
      case 'redeemOfferCode':
      case 'showBillingMessages':
        result = {'refreshRequired': true};
        break;
      case 'queryPreviewCapabilities':
        result = {
          'platform': platform,
          'catalogApi': true,
          'purchaseReady': malformedCapability,
          'accountBound': false,
          'durableEvents': false,
          'deliveryEnabled': false,
        };
        break;
      case 'queryStorefrontCountry':
        result = {
          'countryCode': provider == StoreProvider.apple ? 'USA' : 'US',
        };
        break;
      case 'queryProducts':
        final rows = r.payload['products'] as List;
        result = {
          if (provider == StoreProvider.apple)
            'storefront': 'USA'
          else
            'responseCode': 0,
          'products': [
            for (final raw in rows)
              if (!omitProduct || (raw as Map)['sku'] != 'supporter')
                _row(raw as Map),
          ],
          'issues': [
            if (omitProduct)
              {
                'sku': 'supporter',
                'reason': 'missing',
                if (provider == StoreProvider.google) 'unfetchedCode': null,
              },
          ],
        };
        break;
      case 'abandonSession':
        result = {'closed': true};
        break;
      default:
        if (storeState != null) {
          result = {
            'method': r.method,
            'sessionId': r.sessionId,
            'operationId': r.operationId,
            'epoch': r.epoch,
            'contextId': r.contextId,
            'ledgerRevision': 7,
            if (r.method == 'purchase') ...{
              if (provider == StoreProvider.google)
                'alreadyOwned': storeState == 'failedBeforeSubmission',
              'state': storeState,
              'attemptId': 'ticket',
              'observedAtMs': 100,
            } else ...{
              'productKeys': ['lifetime'],
              if (provider == StoreProvider.google) ...{
                'pending': 1,
                'awaitingAcknowledgement': 1,
              },
              'truncated': false,
              'rejected': 0,
            },
          };
          break;
        }
        if (forgedSuccess)
          return WireReply.success(r.requestId, {'ready': true});
        return WireReply.failure(r.requestId, WireFailure('notReady'));
    }
    // Inject a malformed capability response to test the client boundary itself.
    if (malformedCapability && r.method == 'queryPreviewCapabilities')
      return WireReply.success(r.requestId, result);
    return WireReply.fromMap({
      'protocol': 1,
      'requestId': r.requestId,
      'revision': null,
      'status': 'ok',
      'payload': result,
    }, r);
  }

  Map<String, Object?> _row(Map<Object?, Object?> raw) {
    if (raw['kind'] == 'autoRenewing') {
      return {
        'sku': raw['sku'],
        'kind': raw['kind'],
        'title': 'Monthly',
        'description': '',
        'selectionId': 'monthly-selection',
        'basePlanId': raw['basePlanId'],
        'offerId': null,
        'pricingPhases': [
          {
            'price': {
              'amountDecimal': '9.99',
              'currency': 'USD',
              'displayPrice': r'$9.99',
            },
            'recurrence': 'infiniteRecurring',
            'billingPeriod': 'P1M',
            'cycleCount': null,
          },
        ],
      };
    }
    return {
      'sku': raw['sku'],
      'kind': raw['kind'],
      'title': raw['sku'],
      'description': '',
      'price': {
        'amountDecimal': changedPrice ? '29.99' : '19.99',
        'currency': 'USD',
        'displayPrice': changedPrice ? r'$29.99' : r'$19.99',
      },
      'selectionId': 'selection-${raw['sku']}',
      if (provider == StoreProvider.apple)
        'period': null
      else
        'purchaseOptionId': raw['purchaseOptionId'],
      if (raw['kind'] == 'rental') ...{
        'offerId': null,
        'rentalPeriod': 'P30D',
        'rentalExpirationPeriod': rentalExpiry,
      },
    };
  }
}

Matcher failure(String code) =>
    isA<WireFailure>().having((e) => e.code, 'code', code);
void main() {
  for (final provider in [StoreProvider.apple, StoreProvider.google]) {
    test('scoped subscription presentation $provider', () async {
      final fake = PreviewFake(provider)..typed = true;
      final PurchaseSession session = StorePurchases(
        platform: fake,
      ).session(configFor(provider), contextId: 'ui');
      await session.initialize();
      if (provider == StoreProvider.apple) {
        expect(await session.manageAppleSubscriptions(), isTrue);
        expect(await session.redeemAppleOfferCode(), isTrue);
        await expectLater(
          session.showPlayBillingMessages(),
          throwsA(failure('unsupported')),
        );
      } else {
        expect(await session.showPlayBillingMessages(), isTrue);
        await expectLater(
          session.redeemAppleOfferCode(),
          throwsA(failure('unsupported')),
        );
      }
      expect(fake.requests.last.payload, isEmpty);
      await session.dispose();
    });
  }

  test(
    'Play typed checkout and ownership carry only scoped public values',
    () async {
      final cfg = configFor(StoreProvider.google);
      final fake = PreviewFake(StoreProvider.google)
        ..typed = true
        ..storeState = 'pending';
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'ctx');
      await session.initialize();
      final product = cfg.products.first.storeRefs.single;
      final buy = PurchaseRequest(
        context: cfg.context,
        operationId: 'buy',
        productKey: 'lifetime',
        product: product,
        selectionFingerprint: 'choice',
        quantity: 1,
        configRevision: 1,
      );
      final checkout = await session.purchase(buy);
      expect(checkout.state, CheckoutState.pending);
      fake.storeState = 'failedBeforeSubmission';
      final existing = await session.purchase(
        buy.copyWith(operationId: 'existing'),
      );
      expect(existing.error?.reasonCode, 'itemAlreadyOwned');
      expect(existing.error?.retryable, false);
      expect(fake.requests.last.payload['intent'], 'playPermanentV1');
      final report = await session.playOwnership();
      expect(report.productKeys, ['lifetime']);
      expect(report.awaitingAcknowledgement, 1);
      expect(report.pending, 1);
      expect((await session.queryOwnership(product)).revision, 7);
      expect(fake.requests.last.payload['purchaseOptionId'], 'buy');
      await session.restorePurchases();
      expect(fake.requests.last.method, 'restorePurchases');
      await session.recover();
      expect(fake.requests.last.method, 'recoverPurchases');
      await session.dispose();
    },
  );
  test(
    'Apple checkout preserves state and explicit sync is distinct from recovery',
    () async {
      final cfg = configFor(StoreProvider.apple);
      final fake = PreviewFake(StoreProvider.apple)..typed = true;
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'ctx');
      await session.initialize();
      for (final state in [
        CheckoutState.cancelledConfirmed,
        CheckoutState.pending,
        CheckoutState.resolved,
        CheckoutState.submissionUnknown,
        CheckoutState.failedBeforeSubmission,
      ]) {
        fake.storeState = state.name;
        final result = await session.purchase(
          PurchaseRequest(
            context: cfg.context,
            operationId: state.name,
            productKey: 'lifetime',
            product: cfg.products.first.storeRefs.single,
            selectionFingerprint: 'choice',
            quantity: 1,
            configRevision: 1,
          ),
        );
        expect(result.state, state);
        expect(result.revision, 7);
        expect(result.operationId, state.name);
      }
      expect((await session.appleRecovery()).productKeys, ['lifetime']);
      expect(fake.requests.last.method, 'recoverPurchases');
      await session.restorePurchases();
      expect(fake.requests.last.method, 'restorePurchases');
      await session.dispose();
    },
  );
  for (final provider in [StoreProvider.apple, StoreProvider.google]) {
    for (final mode in [
      VerificationMode.local,
      VerificationMode.serverBacked,
      VerificationMode.hybrid,
    ]) {
      test(
        'negotiated $provider $mode commands preserve scope and never grant',
        () async {
          final cfg = configFor(provider).copyWith(
            verificationMode: mode,
            backendContractRef: mode == VerificationMode.local
                ? null
                : 'backend',
          );
          final fake = PreviewFake(provider)..typed = true;
          final first = StorePurchases(
            platform: fake,
          ).session(cfg, contextId: 'scope-1');
          await first.initialize();
          final cap = await first.capabilities();
          expect(cap.accountSwitching, isTrue);
          expect(cap.verificationMode, mode);
          expect(
            cap.supportsHistorySource(HistorySource.serverAuthoritative),
            mode != VerificationMode.local,
          );
          expect(
            cap.supportsCompletion(CompletionAction.consume),
            provider == StoreProvider.google,
          );
          expect(
            cap.supportsHistorySource(HistorySource.storeVisible),
            provider == StoreProvider.apple,
          );
          expect(
            cap.supportsCommand(
              PreviewFeature.purchase,
              kind: ProductKind.nonConsumable,
            ),
            isTrue,
          );
          expect(
            cap.supportsCommand(
              PreviewFeature.purchase,
              kind: ProductKind.consumable,
            ),
            isFalse,
          );
          expect(cap.purchaseReady, isFalse);
          expect(cap.accountBound, isFalse);
          final next = await first.switchAccount(
            AccountContext(
              subjectRef: 'private-subject',
              associationRef: 'private-link',
            ),
            contextId: 'scope-2',
          );
          expect(next.config.installationHash, cfg.installationHash);
          expect(next.config.configHash, isNot(cfg.configHash));
          expect(
            next.config.copyWith(revision: 2).installationHash,
            isNot(cfg.installationHash),
          );
          await expectLater(
            first.resume(),
            throwsA(failure('transportUnavailable')),
          );
          final ctx = next.config.context;
          final request = PurchaseRequest(
            context: ctx,
            operationId: 'op',
            productKey: 'lifetime',
            product: cfg.products.first.storeRefs.single,
            selectionFingerprint: 'choice',
            quantity: 1,
            configRevision: 1,
          );
          await expectLater(
            next.purchase(request.copyWith(context: cfg.context)),
            throwsA(failure('contextMismatch')),
          );
          await expectLater(
            next.purchase(request),
            throwsA(failure('notReady')),
          );
          final command = fake.requests.last;
          expect(command.epoch, 2);
          expect(command.contextId, 'scope-2');
          expect(command.payload, {
            if (provider == StoreProvider.apple &&
                mode == VerificationMode.local)
              'intent': 'applePermanentV1',
            if (provider == StoreProvider.google &&
                mode == VerificationMode.local)
              'intent': 'playPermanentV1',
            'extension': 'commandsV1',
            'provider': provider.name,
            'mode': mode.name,
            'configRevision': 1,
            'sku': 'lifetime',
            'kind': 'nonConsumable',
            'productKey': 'lifetime',
            'selection': 'choice',
            'quantity': 1,
            if (provider == StoreProvider.google) 'purchaseOptionId': 'buy',
          });
          await expectLater(
            next.queryEntitlement('premium'),
            throwsA(failure('notReady')),
          );
          expect(fake.requests.last.payload['key'], 'premium');
          await expectLater(
            next.history(
              HistoryQuery(
                context: ctx,
                source: HistorySource.locallyObserved,
                limit: 7,
                cursor: 'page',
                snapshotRevision: 3,
              ),
            ),
            throwsA(failure('notReady')),
          );
          expect(fake.requests.last.payload['cursor'], 'page');
          await expectLater(
            next.replay(const ReplayCursor('ledger', 'scope-2', 3), limit: 8),
            throwsA(failure('notReady')),
          );
          expect(fake.requests.last.payload['revision'], 3);
          await expectLater(
            next.confirmDelivery(
              DeliveryConfirmation(
                context: ctx,
                operationId: 'deliver',
                deliveryId: 'd',
                idempotencyKey: 'key',
                confirmationRef: 'ok',
                expectedRevision: 5,
              ),
            ),
            throwsA(failure('notReady')),
          );
          expect(fake.requests.last.payload['deliveryId'], 'd');
          await expectLater(
            next.completePurchase(
              CompletionRequest(
                context: ctx,
                operationId: 'finish',
                transactionRef: 'tx',
                action: provider == StoreProvider.apple
                    ? CompletionAction.finish
                    : CompletionAction.acknowledge,
                expectedRevision: 6,
              ),
            ),
            throwsA(failure('notReady')),
          );
          expect(fake.requests.last.payload['transactionRef'], 'tx');
          fake.forgedSuccess = true;
          await expectLater(
            next.purchase(request),
            throwsA(failure('transportUnavailable')),
          );
          final guest = await next.switchAccount(null, contextId: 'scope-3');
          expect(guest.config.context.account, isNull);
          expect(
            fake.requests
                .where((r) => r.method == 'openSession')
                .map((r) => r.payload['configHash'])
                .toSet(),
            {cfg.installationHash},
          );
          for (final r in fake.requests) {
            expect(r.payload.toString(), isNot(contains('private-')));
          }
          await guest.dispose();
        },
      );
    }
  }
  test('switch fences in-flight reads and competing switches', () async {
    final fake = PreviewFake(StoreProvider.apple)..typed = true;
    final session = StorePurchases(
      platform: fake,
    ).session(configFor(fake.provider), contextId: 'old');
    await session.initialize();
    fake.resumeWait = Completer<void>();
    final pending = expectLater(
      session.resume(),
      throwsA(failure('transportUnavailable')),
    );
    await fake.resumed.future;
    final Future<PurchaseSession> changed = session.switchAccount(
      null,
      contextId: 'next',
    );
    await expectLater(
      session.switchAccount(null, contextId: 'another'),
      throwsA(failure('transportUnavailable')),
    );
    fake.resumeWait!.complete();
    await pending;
    await (await changed).dispose();
    expect(fake.requests.where((r) => r.method == 'openSession'), hasLength(2));
  });
  test(
    'no replacement after failed retirement, downgrade or stale epoch',
    () async {
      for (final scenario in ['timeout', 'downgrade', 'stale']) {
        final fake = PreviewFake(StoreProvider.apple)..typed = true;
        final current = StorePurchases(
          platform: fake,
        ).session(configFor(fake.provider), contextId: 'old');
        await current.initialize();
        await expectLater(
          current.switchAccount(null, contextId: 'old'),
          throwsA(failure('invalidRequest')),
        );
        fake.failClose = scenario == 'timeout';
        fake.typed = scenario != 'downgrade';
        fake.repeatEpoch = scenario == 'stale';
        await expectLater(
          current.switchAccount(null, contextId: 'next'),
          throwsA(
            failure(
              scenario == 'timeout'
                  ? 'timeout'
                  : scenario == 'stale'
                  ? 'contextMismatch'
                  : 'unsupported',
            ),
          ),
        );
        expect(
          fake.requests.where((r) => r.method == 'openSession'),
          hasLength(scenario == 'stale' ? 2 : 1),
        );
        await expectLater(
          current.resume(),
          throwsA(failure('transportUnavailable')),
        );
      }
    },
  );
  test(
    'legacy native peer keeps original pin and declines switching',
    () async {
      final fake = PreviewFake(StoreProvider.apple);
      final cfg = configFor(fake.provider);
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'old');
      await session.initialize();
      expect((await session.capabilities()).typedCommands, isFalse);
      await expectLater(
        session.switchAccount(null, contextId: 'next'),
        throwsA(failure('unsupported')),
      );
      expect(fake.requests[1].payload, {'configHash': cfg.configHash});
      await session.dispose();
    },
  );

  for (final expiry in <String?>['PT48H', null]) {
    test(
      'Play rental expiry $expiry survives unified JSON and separate batches',
      () async {
        final fake = PreviewFake(StoreProvider.google)..rentalExpiry = expiry;
        final base = configFor(StoreProvider.google);
        final cfg = base.copyWith(
          products: [
            for (final kind in [ProductKind.rental, ProductKind.autoRenewing])
              ProductDefinition(
                key: kind.name,
                kind: kind,
                storeRefs: [
                  StoreProductRef(
                    store: base.context.store,
                    sku: kind.name,
                    kind: kind,
                    purchaseOptionId: kind == ProductKind.rental
                        ? 'rent'
                        : null,
                    basePlanId: kind == ProductKind.autoRenewing
                        ? 'base'
                        : null,
                  ),
                ],
                deliveryPolicy: DeliveryPolicy.applicationConfirmed,
                entitlementKeys: [],
              ),
          ],
        );
        final session = StorePurchases(
          platform: fake,
        ).session(cfg, contextId: 'ctx');
        await session.initialize();
        ProductQuery query(List<String> keys) =>
            ProductQuery(context: cfg.context, productKeys: keys);
        final mixed = query(['rental', 'autoRenewing']);
        final before = fake.requests.length;
        await expectLater(
          session.queryProducts(mixed),
          throwsA(failure('invalidRequest')),
        );
        await expectLater(
          session.queryPlayCatalog(mixed),
          throwsA(failure('invalidRequest')),
        );
        expect(fake.requests, hasLength(before));
        final rent = query(['rental']);
        final typed = (await session.queryPlayCatalog(rent)).products.single;
        final unified = await session.queryProducts(rent);
        final decoded = CatalogResult.fromJson(
          jsonDecode(jsonEncode(unified.toJson())) as Map<String, dynamic>,
        );
        expect(decoded, unified);
        final terms = decoded.products.single.offers.single.rentalTerms!;
        expect(typed.rentalPeriod, 'P30D');
        expect(typed.rentalExpirationPeriod, expiry);
        expect(terms.rentalPeriod, typed.rentalPeriod);
        expect(terms.rentalExpirationPeriod, typed.rentalExpirationPeriod);
        expect(terms.playbackPeriod, isNull);
        expect(
          terms.toJson().containsKey('rentalExpirationPeriod'),
          expiry != null,
        );
        expect(terms.copyWith(), terms);
        expect(
          terms.copyWith(clearRentalExpirationPeriod: true),
          RentalTerms(rentalPeriod: 'P30D'),
        );
        final sub = await session.queryProducts(query(['autoRenewing']));
        expect(sub.products.single.ref.basePlanId, 'base');
        await session.dispose();
        await session.dispose();
        expect(
          fake.requests.where((r) => r.method == 'abandonSession'),
          hasLength(1),
        );
      },
    );
  }
  for (final provider in [StoreProvider.apple, StoreProvider.google]) {
    test(
      '$provider normalizes two configured products without granting entitlement',
      () async {
        final fake = PreviewFake(provider), cfg = configFor(provider);
        final session = StorePurchases(
          platform: fake,
        ).session(cfg, contextId: 'ctx');
        expect((await session.initialize()).schemaVersion, 8);
        final cap = await session.capabilities();
        expect(
          await session.storefrontCountry(),
          provider == StoreProvider.apple ? 'USA' : 'US',
        );
        final diagnostics = (await session.diagnostics()).toJson();
        expect(diagnostics.keys.toSet(), {
          'provider',
          'storageState',
          'schemaVersion',
          'storageReason',
          'purchaseReady',
          'accountBound',
          'historyCoverage',
          'retentionPolicyApproved',
        });
        expect(diagnostics['historyCoverage'], 'unknown');
        final queryHistory = HistoryQuery(
          context: cfg.context,
          source: HistorySource.storeVisible,
          limit: 10,
        );
        await expectLater(
          session.history(queryHistory),
          throwsA(
            failure(
              provider == StoreProvider.google ? 'unsupported' : 'notReady',
            ),
          ),
        );
        expect(cap.runtimeEligibility, CapabilityStatus.unknown);
        expect(cap.apiState(PreviewFeature.purchase), PreviewApiState.gated);
        expect(
          cap.apiState(PreviewFeature.storeHistory),
          provider == StoreProvider.google
              ? PreviewApiState.unsupported
              : PreviewApiState.gated,
        );
        expect(cap.provider, provider);
        expect(cap.purchaseReady, false);
        expect(cap.deliveryEnabled, false);
        final query = ProductQuery(
          context: cfg.context,
          productKeys: ['lifetime', 'supporter'],
        );
        final catalog = await session.queryProducts(query);
        expect(catalog.products.length, 2);
        expect(
          catalog.products.first.offers.single.eligibility,
          CapabilityStatus.unknown,
        );
        expect(
          catalog
              .products
              .first
              .offers
              .single
              .pricingPhases
              .single
              .price
              .amountDecimal,
          '19.99',
        );
        fake.changedPrice = true;
        expect(
          (await session.queryProducts(query))
              .products
              .first
              .offers
              .single
              .pricingPhases
              .single
              .price
              .amountDecimal,
          '29.99',
        );
        fake.omitProduct = true;
        final partial = await session.queryProducts(query);
        expect(partial.products.length, 1);
        expect(partial.missing.single.sku, 'supporter');
        await expectLater(
          session.queryEntitlement('premium'),
          throwsA(failure('notReady')),
        );
        await session.dispose();
        await expectLater(
          session.capabilities(),
          throwsA(failure('transportUnavailable')),
        );
      },
    );
  }
  test(
    'gated purchase passes only operation id and rejects fake success',
    () async {
      final cfg = configFor(StoreProvider.apple),
          fake = PreviewFake(StoreProvider.apple);
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'ctx');
      await session.initialize();
      final request = PurchaseRequest(
        context: cfg.context,
        operationId: 'operation',
        productKey: 'lifetime',
        product: cfg.products.first.storeRefs.single,
        selectionFingerprint: 'selection-lifetime',
        quantity: 1,
        configRevision: 1,
      );
      await expectLater(
        session.purchase(request),
        throwsA(failure('notReady')),
      );
      expect(fake.requests.last.operationId, 'operation');
      expect(fake.requests.last.payload, isEmpty);
      fake.forgedSuccess = true;
      await expectLater(
        session.purchase(request),
        throwsA(failure('transportUnavailable')),
      );
      await expectLater(
        session.purchase(request.copyWith(configRevision: 2)),
        throwsA(failure('invalidRequest')),
      );
      await session.dispose();
    },
  );
  test(
    'wrong native platform, malformed capabilities, missing transport and invalid product',
    () async {
      final cfg = configFor(StoreProvider.apple),
          fake = PreviewFake(StoreProvider.google);
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'ctx');
      await session.initialize();
      await expectLater(
        session.capabilities(),
        throwsA(failure('contextMismatch')),
      );
      await expectLater(
        session.queryProducts(
          ProductQuery(context: cfg.context, productKeys: ['wrong']),
        ),
        throwsA(failure('invalidConfiguration')),
      );
      fake.malformedCapability = true;
      await expectLater(
        session.capabilities(),
        throwsA(failure('transportUnavailable')),
      );
      fake.failTransport = true;
      await expectLater(
        session.resume(),
        throwsA(failure('transportUnavailable')),
      );
      await expectLater(
        session.dispose(),
        throwsA(failure('transportUnavailable')),
      );
    },
  );
  test(
    'replay and recovery do not report success or fabricate empty account history',
    () async {
      final cfg = configFor(StoreProvider.apple),
          fake = PreviewFake(StoreProvider.apple);
      final session = StorePurchases(
        platform: fake,
      ).session(cfg, contextId: 'ctx');
      await session.initialize();
      await expectLater(
        session.events(const ReplayCursor('ledger', 'ctx', 0)).first,
        throwsA(failure('notReady')),
      );
      await expectLater(
        session.replay(const ReplayCursor('ledger', 'other', 0), limit: 1),
        throwsA(failure('invalidRequest')),
      );
      for (final action in [
        session.restorePurchases,
        session.refresh,
        session.reconcile,
        session.recover,
        session.rebuild,
      ]) {
        await expectLater(action(), throwsA(failure('notReady')));
      }
      await session.dispose();
    },
  );
}
