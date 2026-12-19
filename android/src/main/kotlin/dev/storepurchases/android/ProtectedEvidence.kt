package dev.storepurchases.android

import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.UUID

internal enum class EvidenceFault { invalid, missing, locked, keyUnavailable, corrupt, mismatch, unavailable, referenced }
internal class EvidenceException(val fault: EvidenceFault): Exception(fault.name)
internal class EvidenceBinding(val contextId: String, val appId: String, val provider: String, val environment: String, val subjectRef: String, val identityDigest: String, products: List<String>) {
    val products = products.toList()
    fun prefix(): ByteArray {
        val values = listOf(contextId,appId,provider,environment,subjectRef,identityDigest)
        fun valid(s: String) = s.isNotEmpty() && s.toByteArray(Charsets.UTF_8).size <= 512 && '\u0000' !in s && Charsets.UTF_8.newEncoder().canEncode(s)
        if (!values.all(::valid) || provider !in setOf("apple","google") || environment !in setOf("production","test","xcode") || (environment == "xcode" && provider != "apple") || !EvidenceReference.isDigest(identityDigest) || products.size !in 1..128 || !products.all(::valid) || products.distinct().size != products.size) throw EvidenceException(EvidenceFault.invalid)
        val ordered = products.sortedWith { a,b ->
            val x = a.toByteArray(Charsets.UTF_8); val y = b.toByteArray(Charsets.UTF_8)
            var result = 0
            for (i in 0 until minOf(x.size,y.size)) { result = (x[i].toInt() and 255).compareTo(y[i].toInt() and 255); if (result != 0) break }
            if (result == 0) x.size.compareTo(y.size) else result
        }
        return ByteArrayOutputStream().apply {
            write("psdk-evidence-v1|".toByteArray(Charsets.UTF_8))
            (values + products.size.toString() + ordered).forEach { val b = it.toByteArray(Charsets.UTF_8); write("${b.size}:".toByteArray(Charsets.UTF_8)); write(b) }
        }.toByteArray()
    }
}
internal class EvidenceReference(val handle: String, val digest: String) {
    init { if (!isHandle(handle) || !isDigest(digest)) throw EvidenceException(EvidenceFault.invalid) }
    val wire get() = "ev1:$handle:$digest"
    companion object {
        fun isDigest(s: String) = Regex("[0-9a-f]{64}").matches(s)
        fun isHandle(s: String) = runCatching { UUID.fromString(s).toString() == s }.getOrDefault(false)
        fun parse(wire: String): EvidenceReference { val p = wire.split(':'); if (p.size != 3 || p[0] != "ev1") throw EvidenceException(EvidenceFault.invalid); return EvidenceReference(p[1],p[2]) }
    }
}
internal interface EvidenceVault {
    fun insert(handle: String, bytes: ByteArray)
    fun read(handle: String): ByteArray
    fun remove(handle: String)
    fun handles(limit: Int): List<String>
}
internal class ProtectedEvidence(private val vault: EvidenceVault) {
    companion object { const val MAX_PROOF = 48 * 1024; const val MAX_RECORD = 120 * 1024
        fun sha256(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
    }
    fun insert(binding: EvidenceBinding, proof: ByteArray): EvidenceReference {
        if (proof.isEmpty() || proof.size > MAX_PROOF) throw EvidenceException(EvidenceFault.invalid)
        val bytes = binding.prefix() + proof
        if (bytes.size > MAX_RECORD) throw EvidenceException(EvidenceFault.invalid)
        val ref = EvidenceReference(UUID.randomUUID().toString(),sha256(bytes))
        vault.insert(ref.handle,bytes)
        if (!vault.read(ref.handle).contentEquals(bytes)) throw EvidenceException(EvidenceFault.corrupt)
        return ref
    }
    fun load(ref: EvidenceReference, binding: EvidenceBinding): ByteArray {
        val prefix = binding.prefix(); val bytes = vault.read(ref.handle)
        if (bytes.size > MAX_RECORD || sha256(bytes) != ref.digest) throw EvidenceException(EvidenceFault.corrupt)
        if (bytes.size < prefix.size || !bytes.copyOfRange(0,prefix.size).contentEquals(prefix)) throw EvidenceException(EvidenceFault.mismatch)
        val proof = bytes.copyOfRange(prefix.size,bytes.size)
        if (proof.isEmpty() || proof.size > MAX_PROOF) throw EvidenceException(EvidenceFault.corrupt)
        return proof
    }
    internal fun handles(limit: Int) = vault.handles(limit)
    internal fun remove(handle: String) = vault.remove(handle)
}

/** Executor only. SQLite writer lock fences local protected writes and explicit GC across processes.
 * No storefront/network calls or application callbacks within this transaction. All reference writers must share this fence. */
internal class EvidenceLedger(private val db: SQLiteStorage, private val evidence: ProtectedEvidence) {
    private fun validate(binding: EvidenceBinding, transactionId: String) {
        binding.prefix()
        val row = db.rows("SELECT c.app_id,c.provider,c.environment,c.subject_ref,t.store_identity_digest FROM transactions t JOIN contexts c ON c.id=t.context_id WHERE t.id=? AND t.context_id=?", arrayOf(transactionId,binding.contextId),1).firstOrNull()
        if (row != listOf(binding.appId,binding.provider,binding.environment,binding.subjectRef,binding.identityDigest)) throw EvidenceException(EvidenceFault.mismatch)
    }
    fun attach(binding: EvidenceBinding, transactionId: String, proof: ByteArray): EvidenceReference {
        var result: EvidenceReference? = null
        LedgerRepository(db).write {
            validate(binding,transactionId)
            val ref = evidence.insert(binding,proof)
            db.execute("UPDATE transactions SET evidence_ref=? WHERE id=? AND context_id=? AND evidence_ref IS NULL", arrayOf(ref.wire,transactionId,binding.contextId))
            if (db.scalar("SELECT changes()") != "1") throw EvidenceException(EvidenceFault.referenced)
            result = ref
        }
        return result ?: throw EvidenceException(EvidenceFault.unavailable)
    }
    fun load(binding: EvidenceBinding, transactionId: String): ByteArray {
        validate(binding,transactionId)
        val wire = db.rows("SELECT evidence_ref FROM transactions WHERE id=? AND context_id=?",arrayOf(transactionId,binding.contextId),1).firstOrNull()?.firstOrNull() ?: throw EvidenceException(EvidenceFault.missing)
        return evidence.load(EvidenceReference.parse(wire),binding)
    }
    fun collectOrphans(limit: Int = 100): Int {
        if (limit !in 1..100) throw EvidenceException(EvidenceFault.invalid)
        var removed = 0
        db.transaction {
            for (handle in evidence.handles(limit)) {
                if (!EvidenceReference.isHandle(handle)) throw EvidenceException(EvidenceFault.corrupt)
                val pattern = "ev1:$handle:%"
                if (db.rows("SELECT 1 FROM transactions WHERE evidence_ref LIKE ? UNION ALL SELECT 1 FROM observations WHERE evidence_ref LIKE ? LIMIT 1",arrayOf(pattern,pattern),1).isEmpty()) { evidence.remove(handle); removed++ }
            }
        }
        return removed
    }
}
