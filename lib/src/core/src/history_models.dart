part of 'domain_models.dart';

final class HistoryQuery extends SdkValue {
  HistoryQuery({
    required this.context,
    required this.source,
    required this.limit,
    this.cursor,
    this.snapshotRevision,
  }) {
    _quantity(limit, 'limit');
    if (cursor case final value?) _id(value, 'cursor');
    if (snapshotRevision case final value?)
      _revision(value, 'snapshotRevision');
    _known(source, 'history source');
    if (limit > 500 || (cursor != null && snapshotRevision == null)) {
      _invalid('history page');
    }
  }

  final PurchaseContext context;
  final HistorySource source;
  final int limit;
  final String? cursor;
  final int? snapshotRevision;

  factory HistoryQuery.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'source',
      'limit',
      'cursor',
      'snapshotRevision',
    });
    return HistoryQuery(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      source: _enum(
        json['source'],
        HistorySource.values,
        HistorySource.unknown,
        'source',
      ),
      limit: _integer(json['limit'], 'limit'),
      cursor: json['cursor'] == null ? null : _string(json['cursor'], 'cursor'),
      snapshotRevision: json['snapshotRevision'] == null
          ? null
          : _integer(json['snapshotRevision'], 'snapshotRevision'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'source': source.name,
    'limit': limit,
    'cursor': cursor,
    'snapshotRevision': snapshotRevision,
  };

  HistoryQuery copyWith({
    PurchaseContext? context,
    HistorySource? source,
    int? limit,
    String? cursor,
    bool clearCursor = false,
    int? snapshotRevision,
    bool clearSnapshotRevision = false,
  }) {
    if (clearCursor && cursor != null) _invalid('cursor copy');
    if (clearSnapshotRevision && snapshotRevision != null)
      _invalid('snapshotRevision copy');
    return HistoryQuery(
      context: context ?? this.context,
      source: source ?? this.source,
      limit: limit ?? this.limit,
      cursor: clearCursor ? null : cursor ?? this.cursor,
      snapshotRevision: clearSnapshotRevision
          ? null
          : snapshotRevision ?? this.snapshotRevision,
    );
  }
}

final class TransactionPage extends SdkValue {
  TransactionPage({
    required this.context,
    required this.source,
    required this.coverage,
    required this.snapshotRevision,
    required List<TransactionSnapshot> transactions,
    this.nextCursor,
  }) : transactions = _freeze(transactions) {
    _revision(snapshotRevision, 'snapshotRevision');
    if (nextCursor case final value?) _id(value, 'nextCursor');
    if (transactions.length > 500) _invalid('history page length');
    _unique(
      transactions.map((transaction) => transaction.transactionRef),
      'history IDs',
    );
    for (final transaction in transactions) {
      if (transaction.context != context ||
          transaction.revision > snapshotRevision) {
        _invalid('history scope or revision');
      }
    }
  }

  final PurchaseContext context;
  final HistorySource source;
  final HistoryCoverage coverage;
  final int snapshotRevision;
  final List<TransactionSnapshot> transactions;
  final String? nextCursor;

  factory TransactionPage.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'context',
      'source',
      'coverage',
      'snapshotRevision',
      'transactions',
      'nextCursor',
    });
    return TransactionPage(
      context: PurchaseContext.fromJson(_map(json['context'], 'context')),
      source: _enum(
        json['source'],
        HistorySource.values,
        HistorySource.unknown,
        'source',
      ),
      coverage: _enum(
        json['coverage'],
        HistoryCoverage.values,
        HistoryCoverage.unknown,
        'coverage',
      ),
      snapshotRevision: _integer(json['snapshotRevision'], 'snapshotRevision'),
      transactions: _list<TransactionSnapshot>(
        json['transactions'],
        'transactions',
        (value) => TransactionSnapshot.fromJson(_map(value, 'transactions')),
      ),
      nextCursor: json['nextCursor'] == null
          ? null
          : _string(json['nextCursor'], 'nextCursor'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'context': context.toJson(),
    'source': source.name,
    'coverage': coverage.name,
    'snapshotRevision': snapshotRevision,
    'transactions': transactions
        .map((value) => value.toJson())
        .toList(growable: false),
    'nextCursor': nextCursor,
  };

  TransactionPage copyWith({
    PurchaseContext? context,
    HistorySource? source,
    HistoryCoverage? coverage,
    int? snapshotRevision,
    List<TransactionSnapshot>? transactions,
    String? nextCursor,
    bool clearNextCursor = false,
  }) {
    if (clearNextCursor && nextCursor != null) _invalid('nextCursor copy');
    return TransactionPage(
      context: context ?? this.context,
      source: source ?? this.source,
      coverage: coverage ?? this.coverage,
      snapshotRevision: snapshotRevision ?? this.snapshotRevision,
      transactions: transactions ?? this.transactions,
      nextCursor: clearNextCursor ? null : nextCursor ?? this.nextCursor,
    );
  }
}
