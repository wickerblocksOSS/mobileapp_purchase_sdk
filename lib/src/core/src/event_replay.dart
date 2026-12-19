/// Null eventId consumes the entire revision.
final class ReplayCursor {
  const ReplayCursor(
    this.ledgerId,
    this.contextId,
    this.revision, {
    this.eventId,
  });
  final String ledgerId, contextId;
  final int revision;
  final String? eventId;
  bool sameScope(ReplayCursor other) =>
      ledgerId == other.ledgerId && contextId == other.contextId;
  int comparePosition(ReplayCursor other) {
    if (!sameScope(other)) throw StateError('Replay scope mismatch');
    final order = revision.compareTo(other.revision);
    if (order != 0) return order;
    if (eventId == other.eventId) return 0;
    if (eventId == null) return 1;
    if (other.eventId == null) return -1;
    return eventId!.compareTo(other.eventId!);
  }
}

enum PurchaseEventKind {
  transactionObservation,
  entitlementChanged,
  checkoutChanged,
  verificationChanged,
  deliveryRequested,
  deliveryChanged,
  completionChanged,
  subscriptionChanged,
  adjustmentRequested,
  adjustmentChanged,
  recoveryChanged,
  reconciliationChanged,
  diagnostic,
  unknown,
}

final class PurchaseLedgerEvent {
  const PurchaseLedgerEvent({
    required this.id,
    required this.kind,
    required this.entityRef,
    required this.revision,
    required this.timestampMs,
  });
  final String id, entityRef;
  final PurchaseEventKind kind;
  final int revision, timestampMs;
}

final class PurchaseReplayPage {
  PurchaseReplayPage({
    required Iterable<PurchaseLedgerEvent> events,
    required this.next,
    required this.hasMore,
    required this.resyncRequired,
  }) : events = List.unmodifiable(events);
  final List<PurchaseLedgerEvent> events;
  final ReplayCursor next;
  final bool hasMore, resyncRequired;
}

enum RecoveryOperation { restore, refresh, reconcile, recover, rebuild }

/// Native binding is deferred until trusted account/context binding exists.
abstract interface class PurchaseReplaySource {
  Future<PurchaseReplayPage> replay(ReplayCursor cursor, {required int limit});
}

/// Pull one page at a time. Checkpoint only after applying the entire page.
Stream<PurchaseReplayPage> replayCommitted(
  PurchaseReplaySource source,
  ReplayCursor cursor, {
  int limit = 32,
}) async* {
  if (limit < 1 || limit > 32) throw ArgumentError.value(limit);
  while (true) {
    final page = await source.replay(cursor, limit: limit);
    if (page.resyncRequired) {
      if (page.events.isNotEmpty ||
          page.hasMore ||
          page.next.contextId != cursor.contextId) {
        throw StateError('Invalid resync response');
      }
      yield page;
      return;
    }
    if (!cursor.sameScope(page.next) ||
        page.events.length > limit ||
        page.next.comparePosition(cursor) < 0 ||
        (page.hasMore && page.events.isEmpty)) {
      throw StateError('Invalid replay page');
    }
    var previous = cursor;
    for (final event in page.events) {
      final position = ReplayCursor(
        cursor.ledgerId,
        cursor.contextId,
        event.revision,
        eventId: event.id,
      );
      if (event.id.isEmpty ||
          position.comparePosition(previous) <= 0 ||
          position.comparePosition(page.next) > 0) {
        throw StateError('Invalid event order');
      }
      previous = position;
    }
    if (page.hasMore && previous.comparePosition(page.next) != 0)
      throw StateError('Invalid continuation');
    yield page;
    if (!page.hasMore) return;
    cursor = page.next;
  }
}

/// Coalesce refreshes within an exact scope; supersession fences old results.
final class RefreshCoalescer<T> {
  final Map<String, Future<T>> _pending = {};
  int _active = 0;
  Future<T> refresh(String scope, Future<T> Function() action) {
    final existing = _pending[scope];
    if (existing != null) return existing;
    if (_active >= 128)
      return Future.error(StateError('Refresh capacity exceeded'));
    _active++;
    late final Future<T> task;
    task = Future<T>.microtask(action)
        .then((value) {
          if (!identical(_pending[scope], task))
            throw StateError('Refresh superseded');
          return value;
        })
        .whenComplete(() {
          _active--;
          if (identical(_pending[scope], task)) _pending.remove(scope);
        });
    _pending[scope] = task;
    return task;
  }

  void supersede(String scope) => _pending.remove(scope);
}
