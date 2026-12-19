import 'dart:async';
import 'dart:math';

import 'mobileapp_purchase_sdk_platform_interface.dart';

import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

import 'apple_catalog.dart';
import 'play_catalog.dart';

/// Development lifecycle handle. Never signals purchase readiness in PSDK-06.
/// The platform is captured at construction; replacement registration cannot
/// redirect an existing client's commands to another implementation.
final class LifecycleClient {
  LifecycleClient(
    this._platform, {
    required this.contextId,
    required this.configHash,
    this.configuration,
    List<StoreProductRef> configuredProducts = const [],
  }) : _configuredProducts = List.unmodifiable(configuredProducts),
       _clientId = _newId();

  final StorePurchasesPlatform _platform;
  final PurchaseSdkConfig? configuration;
  bool _commands = false;
  bool get commandsNegotiated => _commands && _initialized && !_disposed;
  int? get activeEpoch => commandsNegotiated ? _epoch : null;
  String get _pin => _commands ? configuration!.installationHash : configHash;
  Map<String, Object?> get _header => {
    'extension': commandExtension,
    'provider': configuration!.context.store.provider.name,
    'mode': configuration!.verificationMode.name,
    'configRevision': configuration!.revision,
  };
  int? _previousEpoch;
  String? _previousSession;

  /// The previous handle is invalidated before awaiting any in-flight work.
  /// A new session may start only after native retirement is acknowledged.
  Future<LifecycleClient> replaceAccount(
    PurchaseSdkConfig next,
    String newId,
  ) async {
    _check();
    if (!commandsNegotiated) throw WireFailure('unsupported');
    if (configuration!.installationHash != next.installationHash)
      throw WireFailure('invalidConfiguration');
    if (newId == contextId ||
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').hasMatch(newId))
      throw WireFailure('invalidRequest');
    final replacement =
        LifecycleClient(
            _platform,
            contextId: newId,
            configHash: next.configHash,
            configuration: next,
            configuredProducts: _configuredProducts,
          )
          .._previousEpoch = _epoch
          .._previousSession = _session;
    await dispose();
    try {
      await replacement.initialize();
      return replacement;
    } catch (_) {
      await replacement.dispose();
      rethrow;
    }
  }

  final List<StoreProductRef> _configuredProducts;
  final String contextId, configHash, _clientId;
  Future<void> _tail = Future<void>.value();
  String? _session;
  int? _epoch;
  bool _disposed = false;
  bool _initialized = false;
  String? _nativePlatform;
  static const _blockedOperations = {
    'purchase',
    'restorePurchases',
    'reconcile',
    'confirmDelivery',
    'pendingDeliveries',
    'completePurchase',
    'queryOwnership',
    'queryEntitlement',
    'queryHistory',
    'ledgerSnapshot',
    'replayEvents',
    'refreshPurchases',
    'recoverPurchases',
    'rebuildEntitlements',
  };
  bool _openAttempted = false;
  Future<void>? _closing;
  static String _newId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  void _check() {
    if (_disposed) throw WireFailure('transportUnavailable');
  }

  Future<Map<String, Object?>> _send(WireRequest request) async {
    final reply = await _platform.send(request);
    if (request.method != 'abandonSession') _check();
    if (reply.requestId != request.requestId)
      throw WireFailure('transportUnavailable');
    if (reply.error != null) throw reply.error!;
    return reply.payload!;
  }

  WireRequest _scoped(
    String method, [
    Map<String, Object?> payload = const {},
    String? operationId,
  ]) => WireRequest(
    requestId: _newId(),
    method: method,
    operationId: operationId ?? _newId(),
    contextId: contextId,
    sessionId: _session,
    epoch: _epoch,
    payload: payload,
  );

  Future<Map<String, Object?>> initialize() => _serial(() async {
    _check();
    if (_session == null) {
      final negotiated = await _send(
        WireRequest(
          requestId: _newId(),
          method: 'negotiate',
          payload: {
            'minMinor': 0,
            'maxMinor': 0,
            if (configuration != null) 'extension': commandExtension,
          },
        ),
      );
      final platform = negotiated['platform'];
      if (platform is! String || !{'ios', 'android'}.contains(platform))
        throw WireFailure('transportUnavailable');
      if (negotiated['major'] != 1 ||
          negotiated['minor'] != 0 ||
          negotiated['ready'] != false ||
          !validCommandHandshake(
            negotiated['capabilities'],
            requested: configuration != null,
          )) {
        throw WireFailure('transportUnavailable');
      }
      _commands = (negotiated['capabilities'] as List<Object?>).isNotEmpty;
      if (_previousEpoch != null && !_commands)
        throw WireFailure('unsupported');
      if (configuration != null && configHash != configuration!.configHash)
        throw WireFailure('invalidConfiguration');
      if (_commands &&
          configuration!.context.store.provider !=
              (platform == 'ios' ? StoreProvider.apple : StoreProvider.google))
        throw WireFailure('contextMismatch');
      _nativePlatform = platform;
      _check();
      _openAttempted = true;
      final opened = await _send(
        WireRequest(
          requestId: _newId(),
          method: 'openSession',
          operationId: _clientId,
          contextId: contextId,
          payload: {'configHash': _pin, if (_commands) ..._header},
        ),
      );
      // Save the handle before checking disposal so queued close can release it.
      if (opened['contextId'] != contextId ||
          opened['epoch'] is! int ||
          (opened['epoch'] as int) <= (_previousEpoch ?? 0) ||
          opened['sessionId'] is! String ||
          opened['sessionId'] == _previousSession ||
          opened['ready'] != false ||
          opened['readiness'] != 'blocked') {
        throw WireFailure('contextMismatch');
      }
      _session = opened['sessionId'] as String;
      _epoch = opened['epoch'] as int;
    }
    _check();
    final snapshot = await _send(_scoped('initialize', {'configHash': _pin}));
    _check();
    _checkSnapshot(snapshot);
    _initialized = true;
    return snapshot;
  });

  void _checkSnapshot(Map<String, Object?> value) {
    if (value['sessionId'] != _session ||
        value['contextId'] != contextId ||
        value['epoch'] != _epoch ||
        value['ready'] != false ||
        value['readiness'] != 'blocked')
      throw WireFailure('contextMismatch');
  }

  Future<Map<String, Object?>> resume() => _serial(() async {
    _check();
    if (_session == null) throw WireFailure('notReady');
    final snapshot = await _send(_scoped('resume'));
    _check();
    _checkSnapshot(snapshot);
    return snapshot;
  });

  /// Read-only base catalog. The selected products must be from the configuration
  /// captured by the public facade. This is not an account authorization check.
  Future<AppleCatalogResult> queryAppleCatalog(List<StoreProductRef> products) {
    final requested = List<StoreProductRef>.unmodifiable(products);
    return _serial(() async {
      _check();
      if (_session == null) throw WireFailure('notReady');
      const supported = {
        ProductKind.consumable,
        ProductKind.nonConsumable,
        ProductKind.autoRenewing,
        ProductKind.nonRenewing,
      };
      if (requested.isEmpty ||
          requested.length > 8 ||
          requested.map((p) => p.sku).toSet().length != requested.length ||
          requested.any(
            (p) =>
                p.store.provider != StoreProvider.apple ||
                p.store != requested.first.store ||
                !supported.contains(p.kind) ||
                !_configuredProducts.contains(p),
          ))
        throw WireFailure('invalidRequest');
      final payload = await _send(
        _scoped('queryProducts', {
          'appId': requested.first.store.appId,
          'products': [
            for (final p in requested) {'sku': p.sku, 'kind': p.kind.name},
          ],
        }),
      );
      _check();
      try {
        return AppleCatalogResult.decode(payload, requested);
      } on FormatException {
        throw WireFailure('transportUnavailable');
      } on ArgumentError {
        throw WireFailure('transportUnavailable');
      }
    });
  }

  /// Query one Play product family per request using configured options or plans.
  Future<PlayCatalogResult> queryPlayCatalog(
    List<StoreProductRef> products, {
    Map<String, String> offerIds = const {},
  }) {
    final requested = List<StoreProductRef>.unmodifiable(products);
    final offers = Map<String, String>.unmodifiable(offerIds);
    return _serial(() async {
      _check();
      if (_session == null) throw WireFailure('notReady');
      if (offers.keys.any((sku) => !requested.any((p) => p.sku == sku)) ||
          requested.isEmpty ||
          requested.length > 8 ||
          requested.map((p) => p.sku).toSet().length != requested.length ||
          requested.any(
            (p) =>
                p.store.provider != StoreProvider.google ||
                p.store != requested.first.store ||
                (playSubscriptionKinds.contains(p.kind)
                    ? p.basePlanId == null
                    : p.purchaseOptionId == null) ||
                (playSubscriptionKinds.contains(p.kind)) !=
                    (playSubscriptionKinds.contains(requested.first.kind)) ||
                !{
                  ProductKind.consumable,
                  ProductKind.nonConsumable,
                  ProductKind.rental,
                  ...playSubscriptionKinds,
                }.contains(p.kind) ||
                !_configuredProducts.contains(p),
          ))
        throw WireFailure('invalidRequest');
      final payload = await _send(
        _scoped('queryProducts', {
          'appId': requested.first.store.appId,
          'products': [
            for (final p in requested)
              {
                'sku': p.sku,
                'kind': p.kind.name,
                if (playSubscriptionKinds.contains(p.kind))
                  'basePlanId': p.basePlanId
                else
                  'purchaseOptionId': p.purchaseOptionId,
                if (offers.containsKey(p.sku)) 'offerId': offers[p.sku],
              },
          ],
        }),
      );
      _check();
      try {
        return PlayCatalogResult.decode(payload, requested, offerIds: offers);
      } on FormatException {
        throw WireFailure('transportUnavailable');
      } on ArgumentError {
        throw WireFailure('transportUnavailable');
      }
    });
  }

  Future<PlayCapabilityReport> queryPlayCapabilities() => _serial(() async {
    _check();
    if (_session == null) throw WireFailure('notReady');
    final payload = await _send(_scoped('queryPlayCapabilities'));
    _check();
    try {
      return PlayCapabilityReport.decode(payload);
    } on FormatException {
      throw WireFailure('transportUnavailable');
    }
  });

  Future<bool> subscriptionPresentation(String method) => _serial(() async {
    _check();
    if (!commandsNegotiated) throw WireFailure('notReady');
    if (!(_nativePlatform == 'ios'
            ? {'manageSubscriptions', 'redeemOfferCode'}
            : {'showBillingMessages'})
        .contains(method))
      throw WireFailure('unsupported');
    final payload = await _send(_scoped(method));
    if (payload.length != 1 || payload['refreshRequired'] is! bool)
      throw WireFailure('transportUnavailable');
    return payload['refreshRequired'] as bool;
  });

  /// Transient storefront country. Never cached or included in diagnostics.
  Future<String> queryStorefrontCountry() => _serial(() async {
    _check();
    if (!_initialized || _session == null) throw WireFailure('notReady');
    final payload = await _send(_scoped('queryStorefrontCountry'));
    _check();
    final code = payload['countryCode'];
    final size = _nativePlatform == 'ios' ? 3 : 2;
    if (payload.length != 1 ||
        code is! String ||
        code.length != size ||
        !RegExp(r'^[A-Z]+$').hasMatch(code))
      throw WireFailure('transportUnavailable');
    return code;
  });

  /// Capability report describes the implemented API surface, not store availability.
  Future<Map<String, Object?>> previewCapabilities() => _serial(() async {
    _check();
    if (!_initialized || _session == null) throw WireFailure('notReady');
    final value = await _send(_scoped('queryPreviewCapabilities'));
    _check();
    if (value['platform'] != _nativePlatform ||
        value.length != 6 ||
        value['catalogApi'] != true ||
        value['purchaseReady'] != false ||
        value['accountBound'] != false ||
        value['durableEvents'] != false ||
        value['deliveryEnabled'] != false)
      throw WireFailure('transportUnavailable');
    return value;
  });

  // Only these scalar arguments may cross the preview transport.
  static const _arguments = <String, Set<String>>{
    'purchase': {
      'sku',
      'kind',
      'purchaseOptionId',
      'productKey',
      'quantity',
      'selection',
    },
    'queryOwnership': {'sku', 'kind', 'purchaseOptionId', 'basePlanId'},
    'queryEntitlement': {'key'},
    'queryHistory': {'source', 'limit', 'cursor', 'snapshotRevision'},
    'pendingDeliveries': {'limit'},
    'replayEvents': {'ledgerId', 'eventId', 'revision', 'limit'},
    'confirmDelivery': {
      'deliveryId',
      'idempotencyKey',
      'confirmationRef',
      'expectedRevision',
    },
    'completePurchase': {'transactionRef', 'action', 'expectedRevision'},
  };

  /// Only explicit store operations can request execution. Legacy validation
  /// traffic never carries the execution intent.
  Future<Map<String, Object?>> playOperation(
    String method, {
    String? operationId,
    Map<String, Object?> fields = const {},
  }) {
    final config = configuration;
    if (!commandsNegotiated ||
        config == null ||
        config.context.store.provider != StoreProvider.google ||
        config.verificationMode != VerificationMode.local ||
        !{
          'purchase',
          'refreshPurchases',
          'recoverPurchases',
          'restorePurchases',
          'queryOwnership',
        }.contains(method)) {
      return requestGated(method, operationId: operationId, fields: fields);
    }
    final args = Map<String, Object?>.unmodifiable(fields);
    return _serial(() async {
      _check();
      if (args.keys.any(
        (key) => !(_arguments[method] ?? const <String>{}).contains(key),
      ))
        throw WireFailure('invalidRequest');
      try {
        final request = _scoped(method, {
          ...args,
          ..._header,
          'intent': 'playPermanentV1',
        }, operationId);
        final result = await _send(request);
        validatePermanentResult(request, result);
        return result;
      } on FormatException {
        throw WireFailure('transportUnavailable');
      }
    });
  }

  Future<Map<String, Object?>> appleOperation(
    String method, {
    String? operationId,
    Map<String, Object?> fields = const {},
  }) {
    final config = configuration;
    if (!commandsNegotiated ||
        config == null ||
        config.context.store.provider != StoreProvider.apple ||
        config.verificationMode != VerificationMode.local ||
        !{
          'purchase',
          'restorePurchases',
          'recoverPurchases',
        }.contains(method)) {
      return requestGated(method, operationId: operationId, fields: fields);
    }
    final args = Map<String, Object?>.unmodifiable(fields);
    return _serial(() async {
      _check();
      if (args.keys.any(
        (k) => !(_arguments[method] ?? const <String>{}).contains(k),
      ))
        throw WireFailure('invalidRequest');
      try {
        final request = _scoped(method, {
          ...args,
          ..._header,
          'intent': 'applePermanentV1',
        }, operationId);
        final result = await _send(request);
        validatePermanentResult(request, result);
        return result;
      } on FormatException {
        throw WireFailure('transportUnavailable');
      }
    });
  }

  Future<Never> requestGated(
    String method, {
    String? operationId,
    Map<String, Object?> fields = const {},
  }) {
    final args = Map<String, Object?>.unmodifiable(fields);
    return _serial(() async {
      _check();
      if (!_blockedOperations.contains(method))
        throw WireFailure('invalidRequest');
      if (!_initialized || _session == null) throw WireFailure('notReady');
      if (_commands) {
        final allowed = _arguments[method] ?? const <String>{};
        if (args.keys.any((key) => !allowed.contains(key)) ||
            args.values.any((v) => v is! String && v is! int))
          throw WireFailure('invalidRequest');
        final WireRequest command;
        try {
          command = _scoped(method, {..._header, ...args}, operationId);
        } on FormatException {
          throw WireFailure('invalidRequest');
        }
        await _send(command);
      } else {
        await _send(_scoped(method, const {}, operationId));
      }
      _check();
      // Even a faulty or injected platform cannot turn this preview into success.
      throw WireFailure('transportUnavailable');
    });
  }

  /// Invalidates client access immediately. Close is serialized behind in-flight
  /// initialization. Abandonment uses the client ID even if the open reply was
  /// lost. If transport fails the caller receives an error; detach cleans up.
  Future<void> dispose() {
    _disposed = true;
    return _closing ??= _serial(() async {
      try {
        if (_openAttempted) {
          final closed = await _send(
            WireRequest(
              requestId: _newId(),
              method: 'abandonSession',
              operationId: _clientId,
              contextId: contextId,
            ),
          );
          if (closed['closed'] != true)
            throw WireFailure('transportUnavailable');
        }
      } finally {
        _session = null;
        _epoch = null;
        _initialized = false;
        _nativePlatform = null;
      }
    });
  }
}
