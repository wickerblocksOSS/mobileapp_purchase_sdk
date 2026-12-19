part of 'domain_models.dart';

/// Redacted structured operational error; no raw native exception or receipt.
final class SdkError extends SdkValue {
  SdkError({
    required this.code,
    this.reasonCode,
    required this.retryable,
    this.operationId,
  }) {
    if (reasonCode case final value?) _id(value, 'reasonCode');
    if (operationId case final value?) _id(value, 'operationId');
  }

  final SdkErrorCode code;
  final String? reasonCode;
  final bool retryable;
  final String? operationId;

  factory SdkError.fromJson(JsonMap json) {
    _checkKeys(json, <String>{
      'code',
      'reasonCode',
      'retryable',
      'operationId',
    });
    return SdkError(
      code: _enum(
        json['code'],
        SdkErrorCode.values,
        SdkErrorCode.unknown,
        'code',
      ),
      reasonCode: json['reasonCode'] == null
          ? null
          : _string(json['reasonCode'], 'reasonCode'),
      retryable: _boolean(json['retryable'], 'retryable'),
      operationId: json['operationId'] == null
          ? null
          : _string(json['operationId'], 'operationId'),
    );
  }

  @override
  JsonMap toJson() => <String, Object?>{
    'code': code.name,
    'reasonCode': reasonCode,
    'retryable': retryable,
    'operationId': operationId,
  };

  SdkError copyWith({
    SdkErrorCode? code,
    String? reasonCode,
    bool clearReasonCode = false,
    bool? retryable,
    String? operationId,
    bool clearOperationId = false,
  }) {
    if (clearReasonCode && reasonCode != null) _invalid('reasonCode copy');
    if (clearOperationId && operationId != null) _invalid('operationId copy');
    return SdkError(
      code: code ?? this.code,
      reasonCode: clearReasonCode ? null : reasonCode ?? this.reasonCode,
      retryable: retryable ?? this.retryable,
      operationId: clearOperationId ? null : operationId ?? this.operationId,
    );
  }
}
