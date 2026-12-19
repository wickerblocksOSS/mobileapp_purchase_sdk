part of 'domain_models.dart';

enum StoreProvider { unknown, apple, google }

enum StoreEnvironment { unknown, production, test, xcode }

enum ProductKind {
  unknown,
  consumable,
  nonConsumable,
  autoRenewing,
  nonRenewing,
  prepaid,
  installment,
  rental,
  platformExtension,
}

enum VerificationMode { unknown, local, serverBacked, hybrid }

enum OfflinePolicy {
  unknown,
  requireFresh,
  preserveVerifiedPerpetual,
  boundedTerm,
}

enum DeliveryPolicy {
  unknown,
  sdkManaged,
  applicationConfirmed,
  backendConfirmed,
}

enum EntitlementMappingMode { unknown, disabled, optionalMappings }

enum DatabaseLocationPolicy { unknown, managedPrivate }

enum EvidencePolicy { unknown, nativeProtected }

enum CapabilityStatus {
  unknown,
  available,
  unavailable,
  requiresBackend,
  requiresProgramEnrollment,
  requiresUserAction,
}

enum CapabilityScope { unknown, device, storefront, product, account, program }

enum CapabilityKind {
  unknown,
  consumable,
  nonConsumable,
  autoRenewing,
  nonRenewing,
  prepaid,
  installment,
  rental,
  introductoryOffer,
  promotionalOffer,
  winBackOffer,
  redemptionCode,
  replacement,
  familySharing,
  multipleQuantity,
  multiProduct,
  pendingPurchase,
  preorder,
  alternativeBilling,
  externalOffer,
  storefrontManagement,
  refundRequest,
  platformExtension,
}

enum EvidenceSource { unknown, nativeStore, backend, localCache, configuration }

enum CheckoutState {
  unknown,
  prepared,
  presentationAuthorized,
  mayHaveSubmitted,
  pending,
  cancelledConfirmed,
  failedBeforeSubmission,
  submissionUnknown,
  resolved,
}

enum PurchaseState {
  unknown,
  observed,
  pending,
  purchased,
  revoked,
  refunded,
  expired,
}

enum VerificationState {
  unknown,
  notApplicable,
  pending,
  locallyVerified,
  serverVerified,
  rejected,
  unavailable,
  stale,
}

enum DeliveryState {
  unknown,
  notRequired,
  awaiting,
  confirmed,
  adjustmentPending,
  adjusted,
}

enum CompletionState {
  unknown,
  notEligible,
  ready,
  inFlight,
  uncertain,
  completed,
  retryableFailure,
  blocked,
  deadlineAtRisk,
}

enum EntitlementState {
  unknown,
  inactive,
  active,
  grace,
  suspended,
  expired,
  revoked,
}

enum SubscriptionState {
  unknown,
  active,
  grace,
  billingRetry,
  accountHold,
  paused,
  cancelled,
  expired,
  revoked,
  pending,
}

enum OwnershipType { unknown, purchased, familyShared }

enum OfferKind {
  unknown,
  standard,
  introductory,
  promotional,
  winBack,
  rental,
  prepaid,
  installment,
  preorder,
  externalOffer,
}

enum PricingRecurrence {
  unknown,
  nonRecurring,
  finiteRecurring,
  infiniteRecurring,
}

enum HistorySource {
  unknown,
  locallyObserved,
  storeVisible,
  serverAuthoritative,
}

enum HistoryCoverage { unknown, partial, completeForScope }

enum AdjustmentReason { unknown, refund, revocation, reversal }

enum AdjustmentState { unknown, awaiting, confirmed, rejected }

enum CompletionAction { unknown, finish, acknowledge, consume }

enum SdkErrorCode {
  unknown,
  unsupported,
  notReady,
  invalidConfiguration,
  invalidRequest,
  transportUnavailable,
  verificationRejected,
  verificationUnavailable,
  storeUnavailable,
  cancelledConfirmed,
  submissionUnknown,
  offerChanged,
  operationConflict,
  contextMismatch,
  staleRevision,
  deliveryRequired,
  completionBlocked,
  requiresBackend,
  requiresUserAction,
  requiresProgramEnrollment,
  timeout,
  storageFailure,
  internalFailure,
}
