import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

const playSubscriptionKinds = {
  ProductKind.autoRenewing,
  ProductKind.prepaid,
  ProductKind.installment,
};

/// Read-only Google Play exact buy/rent option or explicitly requested offer. Opaque selection is not purchase authority.
final class PlayCatalogEntry {
  const PlayCatalogEntry({
    required this.sku,
    required this.kind,
    required this.purchaseOptionId,
    required this.title,
    required this.description,
    required this.price,
    required this.selectionId,
    this.offerId,
    this.rentalPeriod,
    this.rentalExpirationPeriod,
    this.basePlanId,
    this.pricingPhases = const [],
    this.commitmentPayments,
    this.subsequentCommitmentPayments,
    this.preorderReleaseAt,
    this.preorderPresaleEndAt,
  });
  final String sku, title, description, selectionId;
  final String? purchaseOptionId, basePlanId;
  final List<PricingPhase> pricingPhases;
  final int? commitmentPayments, subsequentCommitmentPayments;

  /// Store-supplied schedule in UTC epoch milliseconds, not a purchase state.
  final int? preorderReleaseAt, preorderPresaleEndAt;
  bool get isPreorder => preorderReleaseAt != null;
  bool get requiresServerLifecycle => playSubscriptionKinds.contains(kind);

  /// Native duration metadata only; not verified transaction expiry.
  final String? offerId, rentalPeriod, rentalExpirationPeriod;
  final ProductKind kind;
  final Money price;
}

enum PlayCatalogIssueKind {
  missing,
  unfetched,
  optionUnavailable,
  invalidResponse,
}

final class PlayCatalogIssue {
  const PlayCatalogIssue(this.kind, this.unfetchedCode);
  final PlayCatalogIssueKind kind;

  /// Separate Google UnfetchedProduct namespace, not BillingResponseCode.
  final int? unfetchedCode;
}

final class PlayCatalogResult {
  PlayCatalogResult._(
    List<PlayCatalogEntry> products,
    Map<String, PlayCatalogIssue> issues,
  ) : products = List.unmodifiable(products),
      issues = Map.unmodifiable(issues);
  final List<PlayCatalogEntry> products;
  final Map<String, PlayCatalogIssue> issues;
  factory PlayCatalogResult.decode(
    Map<String, Object?> payload,
    List<StoreProductRef> requested, {
    Map<String, String> offerIds = const {},
  }) {
    Never bad() => throw const FormatException('Invalid Play catalog response');
    Map<String, Object?> map(Object? v, Set<String> keys) {
      if (v is! Map<String, Object?> ||
          v.length != keys.length ||
          !keys.every(v.containsKey))
        bad();
      return v;
    }

    String id(Object? v) {
      if (v is! String ||
          RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').firstMatch(v)?.end !=
              v.length)
        bad();
      return v;
    }

    String text(Object? v, int max, {bool empty = false}) {
      if (v is! String || v.length > max || (!empty && v.trim().isEmpty)) bad();
      return v;
    }

    final m = map(payload, {'products', 'issues', 'responseCode'});
    final expected = {for (final p in requested) p.sku: p};
    if (expected.length != requested.length ||
        expected.isEmpty ||
        expected.length > 8 ||
        m['responseCode'] != 0)
      bad();
    final rows = m['products'];
    final failures = m['issues'];
    if (rows is! List ||
        failures is! List ||
        rows.length + failures.length != expected.length)
      bad();
    final seen = <String>{};
    final selections = <String>{};
    final products = <PlayCatalogEntry>[];
    final issues = <String, PlayCatalogIssue>{};
    for (final row in rows) {
      final raw = row is Map<String, Object?> ? row : bad();
      final requestedRef = expected[id(raw['sku'])];
      if (requestedRef != null &&
          playSubscriptionKinds.contains(requestedRef.kind)) {
        final kind = requestedRef.kind;
        final item = map(raw, {
          'sku',
          'kind',
          'basePlanId',
          'offerId',
          'title',
          'description',
          'selectionId',
          'pricingPhases',
          if (kind == ProductKind.installment) ...{
            'commitmentPayments',
            'subsequentCommitmentPayments',
          },
        });
        final sku = id(item['sku']);
        final base = id(item['basePlanId']);
        final offer = item['offerId'] == null ? null : id(item['offerId']);
        final selection = id(item['selectionId']);
        if (item['kind'] != kind.name ||
            requestedRef.basePlanId != base ||
            offer != offerIds[sku] ||
            !seen.add(sku) ||
            !selections.add(selection))
          bad();
        final rawPhases = item['pricingPhases'];
        if (rawPhases is! List || rawPhases.isEmpty || rawPhases.length > 16)
          bad();
        final phases = <PricingPhase>[];
        for (final rawPhase in rawPhases) {
          final phase = PricingPhase.fromJson(
            map(rawPhase, {
              'price',
              'recurrence',
              'billingPeriod',
              'cycleCount',
            }),
          );
          final period = phase.billingPeriod;
          if (period == null ||
              !RegExp(
                r'^P(?=.+)(?:[0-9]+Y)?(?:[0-9]+M)?(?:[0-9]+W)?(?:[0-9]+D)?$',
              ).hasMatch(period) ||
              !RegExp(r'[1-9]').hasMatch(period) ||
              phase.price.currency == 'XXX' ||
              phase.price.displayPrice.length > 256)
            bad();
          phases.add(phase);
        }
        if (phases.last.recurrence !=
                (kind == ProductKind.prepaid
                    ? PricingRecurrence.nonRecurring
                    : PricingRecurrence.infiniteRecurring) ||
            phases.last.cycleCount != null ||
            !RegExp(r'[1-9]').hasMatch(phases.last.price.amountDecimal) ||
            phases.any((p) => p.price.currency != phases.last.price.currency) ||
            phases
                .take(phases.length - 1)
                .any(
                  (p) =>
                      p.recurrence != PricingRecurrence.finiteRecurring ||
                      p.cycleCount == null ||
                      p.cycleCount! > 10000,
                ))
          bad();
        final initial = item['commitmentPayments'];
        final subsequent = item['subsequentCommitmentPayments'];
        if (kind == ProductKind.installment &&
            (initial is! int ||
                initial < 1 ||
                initial > 10000 ||
                subsequent is! int ||
                subsequent < 0 ||
                subsequent > 10000))
          bad();
        products.add(
          PlayCatalogEntry(
            sku: sku,
            kind: kind,
            commitmentPayments: initial as int?,
            subsequentCommitmentPayments: subsequent as int?,
            purchaseOptionId: null,
            basePlanId: base,
            title: text(item['title'], 512),
            description: text(item['description'], 2048, empty: true),
            price: phases.first.price,
            selectionId: selection,
            offerId: offer,
            pricingPhases: List.unmodifiable(phases),
          ),
        );
        continue;
      }
      final extended = raw.containsKey('offerId');
      final preorder =
          raw.containsKey('preorderReleaseAt') ||
          raw.containsKey('preorderPresaleEndAt');
      final item = map(raw, {
        'sku',
        'kind',
        'purchaseOptionId',
        'title',
        'description',
        'price',
        'selectionId',
        if (extended) ...{'offerId', 'rentalPeriod', 'rentalExpirationPeriod'},
        if (preorder) ...{'preorderReleaseAt', 'preorderPresaleEndAt'},
      });
      final sku = id(item['sku']);
      final ref = expected[sku];
      final option = id(item['purchaseOptionId']);
      if (ref == null ||
          ref.kind.name != item['kind'] ||
          ref.purchaseOptionId != option ||
          !seen.add(sku))
        bad();
      final offer = item['offerId'] == null ? null : id(item['offerId']);
      if (offer != offerIds[sku] ||
          extended != (offer != null || ref.kind == ProductKind.rental))
        bad();
      String? period(Object? value) {
        if (value == null) return null;
        final s = text(value, 64);
        if (!RegExp(
              r'^P(?=.+)(?:[0-9]+Y)?(?:[0-9]+M)?(?:[0-9]+W)?(?:[0-9]+D)?(?:T(?=.+)(?:[0-9]+H)?(?:[0-9]+M)?(?:[0-9]+(?:\.[0-9]+)?S)?)?$',
            ).hasMatch(s) ||
            !RegExp(r'[1-9]').hasMatch(s))
          bad();
        return s;
      }

      final rental = period(item['rentalPeriod']);
      final expiry = period(item['rentalExpirationPeriod']);
      final release = item['preorderReleaseAt'];
      final presale = item['preorderPresaleEndAt'];
      if (preorder &&
          (ref.kind == ProductKind.rental ||
              release is! int ||
              presale is! int ||
              release < 1 ||
              release > 9007199254740991 ||
              presale < 1 ||
              presale > release))
        bad();
      if ((ref.kind == ProductKind.rental && rental == null) ||
          (ref.kind != ProductKind.rental &&
              (rental != null || expiry != null)))
        bad();
      final selection = id(item['selectionId']);
      if (!selections.add(selection)) bad();
      final price = Money.fromJson(
        map(item['price'], {'amountDecimal', 'currency', 'displayPrice'}),
      );
      if (price.currency == 'XXX' ||
          price.displayPrice.length > 256 ||
          !RegExp(r'[1-9]').hasMatch(price.amountDecimal))
        bad();
      products.add(
        PlayCatalogEntry(
          sku: sku,
          kind: ref.kind,
          purchaseOptionId: option,
          title: text(item['title'], 512),
          description: text(item['description'], 2048, empty: true),
          price: price,
          selectionId: selection,
          offerId: offer,
          rentalPeriod: rental,
          rentalExpirationPeriod: expiry,
          preorderReleaseAt: release as int?,
          preorderPresaleEndAt: presale as int?,
        ),
      );
    }
    for (final row in failures) {
      final item = map(row, {'sku', 'reason', 'unfetchedCode'});
      final sku = id(item['sku']);
      if (!expected.containsKey(sku) || !seen.add(sku)) bad();
      final matches = PlayCatalogIssueKind.values.where(
        (v) => v.name == item['reason'],
      );
      if (matches.length != 1) bad();
      final code = item['unfetchedCode'];
      if (code != null &&
          (code is! int || code < -2147483648 || code > 2147483647))
        bad();
      if (matches.single == PlayCatalogIssueKind.unfetched && code == null)
        bad();
      issues[sku] = PlayCatalogIssue(matches.single, code as int?);
    }
    return PlayCatalogResult._(products, issues);
  }
}

/// Raw feature result codes, not account eligibility or SDK purchase readiness.
final class PlayCapabilityReport {
  PlayCapabilityReport._(Map<String, int> codes, this.verificationKeyConfigured)
    : codes = Map.unmodifiable(codes);
  final Map<String, int> codes;
  final bool verificationKeyConfigured;
  bool supports(String feature) => codes[feature] == 0;
  factory PlayCapabilityReport.decode(Map<String, Object?> payload) {
    final raw = payload['features'];
    final key = payload['verificationKeyConfigured'];
    const names = {'subscriptions', 'subscriptionsUpdate', 'productDetails'};
    if (payload.length != 2 ||
        raw is! Map<String, Object?> ||
        raw.length != names.length ||
        !names.every(raw.containsKey) ||
        key is! bool) {
      throw const FormatException('Invalid Play capability report');
    }
    final codes = <String, int>{};
    for (final name in names) {
      final value = raw[name];
      if (value is! int || value < -2147483648 || value > 2147483647)
        throw const FormatException('Invalid feature response');
      codes[name] = value;
    }
    return PlayCapabilityReport._(codes, key);
  }
}

/// Single-item replacement intent. The native/server integration must validate eligibility.
/// Does not grant access, reserve a checkout, or imply purchase support.
enum PlaySubscriptionReplacementMode {
  withTimeProration,
  chargeProratedPrice,
  withoutProration,
  chargeFullPrice,
  deferred,
}

/// Official Google Play management link for a configured subscription. No token or account data.
Uri playSubscriptionManagementUri(StoreProductRef product) {
  if (product.store.provider != StoreProvider.google ||
      !playSubscriptionKinds.contains(product.kind) ||
      product.basePlanId == null) {
    throw ArgumentError('Expected a Google auto-renewing subscription');
  }
  return Uri.https('play.google.com', '/store/account/subscriptions', {
    'sku': product.sku,
    'package': product.store.appId,
  });
}
