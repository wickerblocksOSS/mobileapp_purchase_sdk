import 'package:mobileapp_purchase_sdk/src/core/mobileapp_purchase_sdk_core.dart';

/// StoreKit 2 base catalog metadata only. A selection ID is not purchase authority.
final class AppleCatalogEntry {
  const AppleCatalogEntry({
    required this.sku,
    required this.kind,
    required this.title,
    required this.description,
    required this.price,
    required this.period,
    required this.selectionId,
    this.familyShareable,
  });
  final String sku, title, description, selectionId;
  final ProductKind kind;
  final Money price;
  final String? period;

  /// Storefront metadata, not evidence of a shared acquisition.
  final bool? familyShareable;
}

enum AppleCatalogIssue { missing, typeMismatch, invalidMetadata }

final class AppleCatalogResult {
  AppleCatalogResult._(
    this.storefront,
    List<AppleCatalogEntry> products,
    Map<String, AppleCatalogIssue> issues,
  ) : products = List.unmodifiable(products),
      issues = Map.unmodifiable(issues);
  final String storefront;
  final List<AppleCatalogEntry> products;
  final Map<String, AppleCatalogIssue> issues;

  /// Validates an exact partition of the requested SKU set. No unknown products,
  /// duplicate products, invented currencies, or unexpected type may pass.
  factory AppleCatalogResult.decode(
    Map<String, Object?> payload,
    List<StoreProductRef> requested,
  ) {
    Never bad() =>
        throw const FormatException('Invalid Apple catalog response');
    String id(Object? x) {
      if (x is! String ||
          RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$').firstMatch(x)?.end !=
              x.length)
        bad();
      return x;
    }

    String text(Object? x, int max, {bool empty = false}) {
      if (x is! String || (!empty && x.trim().isEmpty) || x.length > max) bad();
      return x;
    }

    Map<String, Object?> map(Object? x, Set<String> keys) {
      if (x is! Map<String, Object?> ||
          x.length != keys.length ||
          !keys.every(x.containsKey))
        bad();
      return x;
    }

    final m = map(payload, {'storefront', 'products', 'issues'});
    final expected = {for (final p in requested) p.sku: p.kind};
    if (expected.length != requested.length ||
        expected.isEmpty ||
        expected.length > 8)
      bad();
    final seen = <String>{};
    final selections = <String>{};
    final rows = m['products'];
    final problems = m['issues'];
    if (rows is! List ||
        problems is! List ||
        rows.length + problems.length != expected.length)
      bad();
    final products = <AppleCatalogEntry>[];
    for (final row in rows) {
      final item = map(row, {
        'sku',
        'kind',
        'title',
        'description',
        'price',
        'period',
        'selectionId',
        if (row is Map && row.containsKey('familyShareable')) 'familyShareable',
      });
      final family = item['familyShareable'];
      if (family != null && family is! bool) bad();
      final sku = id(item['sku']);
      final kind = expected[sku];
      if (kind == null || item['kind'] != kind.name || !seen.add(sku)) bad();
      final selection = id(item['selectionId']);
      if (!selections.add(selection)) bad();
      final period = item['period'];
      if (kind == ProductKind.autoRenewing
          ? period is! String ||
                !RegExp(r'^P[1-9][0-9]*[DWMY]$').hasMatch(period)
          : period != null)
        bad();
      final price = Money.fromJson(
        map(item['price'], {'amountDecimal', 'currency', 'displayPrice'}),
      );
      if (price.currency == 'XXX' || price.displayPrice.length > 256) bad();
      products.add(
        AppleCatalogEntry(
          sku: sku,
          kind: kind,
          title: text(item['title'], 512),
          description: text(item['description'], 2048, empty: true),
          price: price,
          period: period as String?,
          selectionId: selection,
          familyShareable: family as bool?,
        ),
      );
    }
    final issues = <String, AppleCatalogIssue>{};
    for (final row in problems) {
      final item = map(row, {'sku', 'reason'});
      final sku = id(item['sku']);
      if (!expected.containsKey(sku) || !seen.add(sku)) bad();
      final issue = AppleCatalogIssue.values.where(
        (v) => v.name == item['reason'],
      );
      if (issue.length != 1) bad();
      issues[sku] = issue.single;
    }
    return AppleCatalogResult._(id(m['storefront']), products, issues);
  }
}
