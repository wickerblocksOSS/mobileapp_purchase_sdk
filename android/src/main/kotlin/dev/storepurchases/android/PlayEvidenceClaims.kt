package dev.storepurchases.android

import java.security.Signature
import java.security.interfaces.RSAPublicKey
import android.util.Base64
import org.json.JSONObject

/** Signed receipt authenticity, not current Play validity. No BillingClient runtime yet.
 * Expected key, account association and environment MUST come from native trusted config.
 * Google receipt signature does not attest environment; backend verification is required
 * for authoritative environment/account/ownership conclusions. */
internal object PlayEvidenceClaims {
    fun signatureValid(key: RSAPublicKey, json: ByteArray, signature: ByteArray): Boolean {
        if (key.modulus.bitLength() < 2048 || json.isEmpty() || json.size > ProtectedEvidence.MAX_PROOF || signature.isEmpty() || signature.size > 1024) return false
        return listOf("SHA256withRSA", "SHA1withRSA").any { algorithm ->
            runCatching { Signature.getInstance(algorithm).run { initVerify(key); update(json); verify(signature) } }.getOrDefault(false)
        }
    }
    fun proof(key: RSAPublicKey, originalJson: String, signatureBase64: String, binding: EvidenceBinding,
              actualPackage: String, expectedAccountId: String?): ByteArray {
        binding.prefix()
        val json = originalJson.toByteArray(Charsets.UTF_8)
        if (signatureBase64.length !in 1..2048 || binding.provider != "google" || binding.appId != actualPackage) throw EvidenceException(EvidenceFault.mismatch)
        val signature = try { Base64.decode(signatureBase64, Base64.NO_WRAP) } catch (_: IllegalArgumentException) { throw EvidenceException(EvidenceFault.invalid) }
        if (!signatureValid(key,json,signature)) throw EvidenceException(EvidenceFault.corrupt)
        try {
            val claim = JSONObject(originalJson)
            val packageId = claim.opt("packageName") as? String
            val token = claim.opt("purchaseToken") as? String ?: claim.opt("token") as? String
            if (claim.has("purchaseToken") && claim.has("token") && claim.opt("purchaseToken") != claim.opt("token")) throw EvidenceException(EvidenceFault.mismatch)
            val single = claim.opt("productId") as? String
            val array = claim.optJSONArray("productIds")
            val products = if (array == null) listOfNotNull(single) else (0 until array.length()).map { array.get(it) as? String ?: throw EvidenceException(EvidenceFault.invalid) }
            if (single != null && array != null && products != listOf(single)) throw EvidenceException(EvidenceFault.mismatch)
            val account = if (claim.has("obfuscatedAccountId")) claim.opt("obfuscatedAccountId") as? String ?: throw EvidenceException(EvidenceFault.invalid) else null
            if (packageId != actualPackage || token.isNullOrBlank() || products.size != binding.products.size || products.toSet() != binding.products.toSet() || account != expectedAccountId ||
                LedgerIdentity.digest("google",actualPackage,binding.environment,token) != binding.identityDigest) throw EvidenceException(EvidenceFault.mismatch)
            // Preserve original signed bytes, not reserialized JSON. State, quantities and
            // revocation semantics are interpreted by the future transaction reducer.
            val proof = "play-rsa-v1|${json.size}:".toByteArray(Charsets.UTF_8) + json + signature
            if (proof.size > ProtectedEvidence.MAX_PROOF) throw EvidenceException(EvidenceFault.invalid)
            return proof
        } catch (e: EvidenceException) { throw e } catch (_: Exception) { throw EvidenceException(EvidenceFault.invalid) }
    }
}
