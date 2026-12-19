#if canImport(StoreKit) && canImport(CryptoKit) && os(iOS)
import Foundation
import StoreKit

/// Accept only a StoreKit verified result, never a Dart-supplied JWS or unsafePayloadValue.
/// The expected account token must come from the native context mapping; nil means local-only.
/// A verified historical JWS is not evidence of current ownership.
enum StoreKitEvidenceClaims {
    static func proof(_ result: VerificationResult<Transaction>, binding: EvidenceBinding, expectedAccountToken: UUID?, familyRecipientAuthorized: Bool = false) throws -> Data {
        guard case .verified(let tx) = result, binding.provider == "apple", binding.appId == Bundle.main.bundleIdentifier,
              binding.products.count == 1, binding.products.first == tx.productID,
              ((tx.ownershipType == .purchased && tx.appAccountToken == expectedAccountToken) || (tx.ownershipType == .familyShared && familyRecipientAuthorized && tx.appAccountToken == nil && tx.productType == .nonConsumable)) else { throw EvidenceFault.mismatch }
        let jws = result.jwsRepresentation
        let proof = Data(jws.utf8)
        guard !proof.isEmpty, proof.count <= ProtectedEvidence.maxProof else { throw EvidenceFault.invalid }
        let parts = jws.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw EvidenceFault.corrupt }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              claims["bundleId"] as? String == binding.appId, claims["productId"] as? String == tx.productID,
              claims["transactionId"] as? String == String(tx.id),
              let environment = claims["environment"] as? String else { throw EvidenceFault.mismatch }
        let mapped = ["Production": "production", "Sandbox": "test", "Xcode": "xcode"]
        guard mapped[environment] == binding.environment,
              try LedgerIdentity.digest(provider: "apple", appId: binding.appId, environment: binding.environment, storeId: String(tx.id)) == binding.identityDigest else { throw EvidenceFault.mismatch }
        return proof
    }
}
#endif
