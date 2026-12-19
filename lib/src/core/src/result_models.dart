part of 'domain_models.dart';

/// Operational results distinguish success from failure without a null/false sentinel.
sealed class SdkResult<T> {
  const SdkResult();

  factory SdkResult.fromJson(JsonMap json, T Function(Object?) decode) {
    final kind = _string(json['kind'], 'result kind');
    if (kind == 'success') {
      _checkKeys(json, <String>{'kind', 'value'});
      if (!json.containsKey('value')) _invalid('result value');
      return SdkSuccess<T>(decode(json['value']));
    }
    if (kind == 'failure') {
      _checkKeys(json, <String>{'kind', 'error'});
      return SdkFailure<T>(SdkError.fromJson(_map(json['error'], 'error')));
    }
    _invalid('result kind');
  }

  JsonMap toJson(Object? Function(T) encode);
}

final class SdkSuccess<T> extends SdkResult<T> {
  const SdkSuccess(this.value);
  final T value;

  @override
  JsonMap toJson(Object? Function(T) encode) => <String, Object?>{
    'kind': 'success',
    'value': encode(value),
  };
}

final class SdkFailure<T> extends SdkResult<T> {
  const SdkFailure(this.error);
  final SdkError error;

  @override
  JsonMap toJson(Object? Function(T) encode) => <String, Object?>{
    'kind': 'failure',
    'error': error.toJson(),
  };
}
