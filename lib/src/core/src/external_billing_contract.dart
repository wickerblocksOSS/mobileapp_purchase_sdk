import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'backend_contract.dart';
import 'domain_models.dart';

/// Draft PSDK-36 contract, not runtime launch authority or a store entitlement.
enum ExternalEligibility { eligible, ineligible, unknown }

enum ExternalGate {
  candidate,
  disabled,
  requiresApproval,
  unavailable,
  unknown,
  invalid,
  cancelled,
  expired,
}

enum ExternalChoice { external, store, cancelled, unknown }

enum ExternalLaunchState { submitted, cancelled, unknown }

enum ExternalReportState {
  pending,
  uncertain,
  confirmed,
  rejected,
  deadlineMissed,
}

enum ExternalDisclosureOwner { nativeStore, host }

bool _validRef(String value) =>
    RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,255}$').hasMatch(value);
bool _country(String value) => RegExp(r'^[A-Z]{2}$').hasMatch(value);
void _require(bool value) {
  if (!value) throw const FormatException('Invalid external billing contract');
}

/// Country must be normalized by an approved program-specific adapter.
/// Approval references are non-secret locators, not evidence of enrollment.
final class ExternalProgramConfig {
  ExternalProgramConfig({
    required this.programId,
    required this.providerId,
    required this.scope,
    required Set<String> countries,
    required this.disclosureOwner,
    this.enabled = false,
    this.approvalRef,
  }) : countries = Set.unmodifiable(countries) {
    _require(
      _validRef(programId) &&
          _validRef(providerId) &&
          countries.isNotEmpty &&
          countries.every(_country) &&
          (approvalRef == null || _validRef(approvalRef!)),
    );
  }
  final String programId, providerId;
  final BackendScope scope;
  final Set<String> countries;
  final ExternalDisclosureOwner disclosureOwner;
  final bool enabled;
  final String? approvalRef;
  @override
  String toString() => 'ExternalProgramConfig(<redacted>)';
}

/// Facts must be independently sourced by the trusted host, never a provider
/// response or caller assertion. A candidate is not permission to launch.
final class ExternalPreflight {
  const ExternalPreflight({
    required this.scope,
    required this.programId,
    required this.providerId,
    required this.country,
    required this.eligibility,
    required this.approvalVerified,
    required this.backendAuthenticated,
    required this.nativeAvailable,
    required this.disclosureCompleted,
    required this.choice,
    required this.nowMs,
    required this.expiresAtMs,
  });
  final BackendScope scope;
  final String programId, providerId;
  final String? country;
  final ExternalEligibility eligibility;
  final bool approvalVerified,
      backendAuthenticated,
      nativeAvailable,
      disclosureCompleted;
  final ExternalChoice choice;
  final int nowMs, expiresAtMs;
}

ExternalGate evaluateExternalProgram(
  ExternalProgramConfig config,
  ExternalPreflight fact,
) {
  if (!config.enabled) return ExternalGate.disabled;
  if (config.scope.bindingDigest != fact.scope.bindingDigest ||
      config.programId != fact.programId ||
      config.providerId != fact.providerId ||
      fact.nowMs < 0 ||
      fact.expiresAtMs < 0 ||
      fact.nowMs > maxSafeRevision ||
      fact.expiresAtMs > maxSafeRevision)
    return ExternalGate.invalid;
  if (config.approvalRef == null || !fact.approvalVerified)
    return ExternalGate.requiresApproval;
  if (!fact.backendAuthenticated || !fact.nativeAvailable)
    return ExternalGate.unavailable;
  if (fact.nowMs >= fact.expiresAtMs) return ExternalGate.expired;
  if (fact.country == null ||
      !_country(fact.country!) ||
      fact.eligibility == ExternalEligibility.unknown)
    return ExternalGate.unknown;
  if (!config.countries.contains(fact.country) ||
      fact.eligibility == ExternalEligibility.ineligible) {
    return ExternalGate.unavailable;
  }
  if (fact.choice == ExternalChoice.cancelled ||
      fact.choice == ExternalChoice.store)
    return ExternalGate.cancelled;
  if (fact.choice != ExternalChoice.external || !fact.disclosureCompleted)
    return ExternalGate.unknown;
  return ExternalGate.candidate;
}

/// Only opaque locators, never the store's external transaction token or card data.
final class ExternalAttempt {
  ExternalAttempt({
    required this.config,
    required this.attemptRef,
    required this.idempotencyKey,
    required this.tokenRef,
    required this.quoteDigest,
    required this.expiresAtMs,
  }) {
    _require(
      [attemptRef, idempotencyKey, tokenRef].every(_validRef) &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(quoteDigest) &&
          expiresAtMs > 0 &&
          expiresAtMs <= maxSafeRevision,
    );
  }
  final ExternalProgramConfig config;
  final String attemptRef, idempotencyKey, tokenRef, quoteDigest;
  final int expiresAtMs;
  @override
  String toString() => 'ExternalAttempt(<redacted>)';
}

/// Submitted means provider interaction only. It never means paid or verified.
abstract interface class ExternalProviderAdapter {
  Future<ExternalLaunchState> launch(ExternalAttempt attempt);
  Future<ExternalLaunchState> reconcile(ExternalAttempt attempt);
}

/// Backend-verified receipt observation. Never feeds the native store reducer.
final class ExternalReceiptObservation {
  ExternalReceiptObservation({
    required this.attempt,
    required this.receiptRef,
    required this.observedAtMs,
    required this.reportingDeadlineMs,
  }) {
    _require(
      _validRef(receiptRef) &&
          observedAtMs >= 0 &&
          observedAtMs <= maxSafeRevision &&
          reportingDeadlineMs > 0 &&
          reportingDeadlineMs <= maxSafeRevision,
    );
  }
  final ExternalAttempt attempt;
  final String receiptRef;
  final int observedAtMs, reportingDeadlineMs;
  @override
  String toString() => 'ExternalReceiptObservation(<redacted>)';
}

/// Draft only: implementation must authenticate, bind the receipt to the exact
/// attempt and independently establish program-specific reporting obligations.
abstract interface class ExternalReceiptVerifier {
  Future<ExternalReceiptObservation?> verify(ExternalAttempt attempt);
  Future<ExternalReceiptObservation?> reconcile(ExternalAttempt attempt);
}

/// Reporting is not delivery or settlement. Refund/reversal handling is separate
/// and must be verified in the external provider namespace.
abstract interface class ExternalReportingAdapter {
  Future<ExternalReportState> report(
    ExternalReceiptObservation receipt,
    String reportingKey,
  );
  Future<ExternalReportState> status(
    ExternalReceiptObservation receipt,
    String reportingKey,
  );
}

/// Recheck immediately before a prospective launch. This has no side effects.
ExternalGate evaluateExternalAttempt(
  ExternalAttempt attempt,
  ExternalPreflight fact,
) {
  final gate = evaluateExternalProgram(attempt.config, fact);
  if (gate != ExternalGate.candidate) return gate;
  if (fact.nowMs >= attempt.expiresAtMs) return ExternalGate.expired;
  return gate;
}

/// External refunds are separate verified observations, not native store grants.
enum ExternalAdjustmentKind { refund, reversal }

final class ExternalAdjustmentObservation {
  ExternalAdjustmentObservation({
    required this.receipt,
    required this.adjustmentRef,
    required this.kind,
    required this.observedAtMs,
  }) {
    _require(
      _validRef(adjustmentRef) &&
          observedAtMs >= receipt.observedAtMs &&
          observedAtMs <= maxSafeRevision,
    );
  }
  final ExternalReceiptObservation receipt;
  final String adjustmentRef;
  final ExternalAdjustmentKind kind;
  final int observedAtMs;
  @override
  String toString() => 'ExternalAdjustmentObservation(<redacted>)';
}

abstract interface class ExternalAdjustmentVerifier {
  Future<ExternalAdjustmentObservation?> reconcile(
    ExternalReceiptObservation receipt,
    String adjustmentRef,
  );
}

String _fingerprint(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();

/// Correlation only. An authenticated host must verify the underlying evidence.
extension ExternalAttemptBinding on ExternalAttempt {
  String get namespace => _fingerprint([
    for (final field in ['provider', 'appId', 'environment'])
      config.scope.toJson()[field],
    config.programId,
    config.providerId,
  ]);

  String get binding => _fingerprint([
    'external-attempt-v1',
    namespace,
    config.scope.bindingDigest,
    config.approvalRef,
    config.disclosureOwner.name,
    config.countries.toList()..sort(),
    attemptRef,
    idempotencyKey,
    tokenRef,
    quoteDigest,
    expiresAtMs,
  ]);

  /// Run against trusted time at reservation. Never use a cached candidate
  /// as launch authority. A disabled program cannot create a new attempt.
  ExternalGate recheck(ExternalPreflight fact, {required int nowMs}) {
    final gate = evaluateExternalAttempt(this, fact);
    if (gate != ExternalGate.candidate) return gate;
    if (nowMs < fact.nowMs || nowMs > maxSafeRevision)
      return ExternalGate.invalid;
    if (nowMs >= fact.expiresAtMs || nowMs >= expiresAtMs)
      return ExternalGate.expired;
    return gate;
  }
}

enum ExternalReportAction { reserve, readStatus, escalate, complete }

/// A verified historical obligation survives a later launch disablement.
/// A reserve decision requires atomic pending -> uncertain before any I/O.
/// No result here authorizes payment, delivery or a native entitlement.
({String key, ExternalReportAction action}) planExternalReport({
  required ExternalAttempt original,
  required ExternalReceiptObservation verified,
  required ExternalReportState state,
  required int nowMs,
}) {
  _require(
    original.config.enabled &&
        original.config.approvalRef != null &&
        original.binding == verified.attempt.binding &&
        nowMs >= verified.observedAtMs &&
        nowMs <= maxSafeRevision,
  );
  final key = _fingerprint([
    original.namespace,
    verified.receiptRef,
    'external-report-v1',
  ]);
  final action = switch (state) {
    ExternalReportState.confirmed => ExternalReportAction.complete,
    ExternalReportState.rejected => ExternalReportAction.escalate,
    ExternalReportState.uncertain ||
    ExternalReportState.deadlineMissed => ExternalReportAction.readStatus,
    ExternalReportState.pending =>
      nowMs >= verified.reportingDeadlineMs
          ? ExternalReportAction.escalate
          : ExternalReportAction.reserve,
  };
  return (key: key, action: action);
}
