import 'dart:convert';

import 'package:crypto/crypto.dart';

part 'domain_enums.dart';
part 'identity_models.dart';
part 'catalog_models.dart';
part 'error_models.dart';
part 'catalog_results.dart';
part 'configuration_models.dart';
part 'transaction_models.dart';
part 'one_time_acquisitions.dart';
part 'subscription_controller.dart';
part 'entitlement_models.dart';
part 'history_models.dart';
part 'result_models.dart';

/// Draft, local value contract. This is not the native channel protocol.
typedef JsonMap = Map<String, Object?>;

/// Immutable value semantics, not a trusted purchase or entitlement authority.
abstract class SdkValue {
  const SdkValue();

  JsonMap toJson();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SdkValue &&
          runtimeType == other.runtimeType &&
          _canonical(toJson()) == _canonical(other.toJson()));

  @override
  int get hashCode => Object.hash(runtimeType, _canonical(toJson()));

  // Never stringify payloads, identifiers, display data or account references.
  @override
  String toString() => '$runtimeType(<redacted>)';
}

Object? _canonicalValue(Object? value) {
  if (value is Map<String, Object?>) {
    final keys = value.keys.toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalValue(value[key]),
    };
  }
  if (value is List<Object?>) {
    return value.map(_canonicalValue).toList(growable: false);
  }
  return value;
}

String _canonical(JsonMap json) => jsonEncode(_canonicalValue(json));

Never _invalid(String field) => throw FormatException('Invalid $field');

void _checkKeys(JsonMap json, Set<String> allowed) {
  if (json.keys.any((key) => !allowed.contains(key))) {
    _invalid('model fields');
  }
}

String _string(Object? value, String field) {
  if (value is! String) _invalid(field);
  return value;
}

int _integer(Object? value, String field) {
  if (value is! int) _invalid(field);
  return value;
}

bool _boolean(Object? value, String field) {
  if (value is! bool) _invalid(field);
  return value;
}

JsonMap _map(Object? value, String field) {
  if (value is! Map<String, Object?>) _invalid(field);
  return value;
}

List<T> _list<T>(Object? value, String field, T Function(Object?) decode) {
  if (value is! List<Object?> || value.length > 10000) _invalid(field);
  return value.map(decode).toList(growable: false);
}

E _enum<E extends Enum>(
  Object? value,
  List<E> values,
  E unknown,
  String field,
) {
  final name = _string(value, field);
  if (name.isEmpty || name.length > 128) _invalid(field);
  for (final item in values) {
    if (item.name == name) return item;
  }
  return unknown;
}

DateTime _date(Object? value, String field) {
  final text = _string(value, field);
  final date = DateTime.tryParse(text);
  if (date == null || !date.isUtc || date.toIso8601String() != text) {
    _invalid(field);
  }
  return date;
}

void _utc(DateTime date, String field) {
  if (!date.isUtc || date.year < 1 || date.year > 9999) _invalid(field);
}

void _id(String value, String field) {
  if (value.contains(RegExp(r'\s')) ||
      !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$').hasMatch(value)) {
    _invalid(field);
  }
}

void _display(String value, String field) {
  if (value.trim().isEmpty || value.length > 4096) _invalid(field);
}

const int maxPurchaseQuantity = 2147483647;
const int maxSafeRevision = 9007199254740991;

void _quantity(int value, String field) {
  if (value < 1 || value > maxPurchaseQuantity) _invalid(field);
}

void _revision(int value, String field) {
  if (value < 0 || value > maxSafeRevision) _invalid(field);
}

void _unique<T>(Iterable<T> values, String field) {
  final seen = <T>{};
  for (final value in values) {
    if (!seen.add(value)) _invalid(field);
  }
}

List<T> _freeze<T>(List<T> values, {String Function(T)? key}) {
  if (values.length > 10000) _invalid('list length');
  final copy = List<T>.of(values);
  if (key case final sortKey?) {
    copy.sort((a, b) => sortKey(a).compareTo(sortKey(b)));
  }
  return List<T>.unmodifiable(copy);
}

void _known(Enum value, String field) {
  if (value.name == 'unknown') _invalid(field);
}

void _interval(DateTime? start, DateTime? end, String field) {
  if (start != null && end != null && !end.isAfter(start)) _invalid(field);
}
