package dev.storepurchases.android

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.UserNotAuthenticatedException
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Device-bound key, private no-backup files; never encrypts SQLite or its columns.
 * Caller must hold the EvidenceLedger writer fence for mutations. */
internal class KeystoreEvidenceVault(context: Context, ledgerId: String): EvidenceVault {
    private val dir: File
    private val alias: String
    init {
        if (!EvidenceReference.isHandle(ledgerId)) throw EvidenceException(EvidenceFault.invalid)
        val base = PrivateLedgerPath.resolve(context.applicationContext.noBackupFilesDir).parentFile!!
        dir = File(base,"evidence-$ledgerId")
        if (!dir.isDirectory && !dir.mkdir() && !dir.isDirectory) throw EvidenceException(EvidenceFault.unavailable)
        if (dir.canonicalFile != dir.absoluteFile || !OsConstants.S_ISDIR(Os.lstat(dir.path).st_mode)) throw EvidenceException(EvidenceFault.invalid)
        alias = "dev.storepurchases.evidence.v1.$ledgerId"
    }
    private fun file(handle: String): File {
        if (!EvidenceReference.isHandle(handle)) throw EvidenceException(EvidenceFault.invalid)
        val f = File(dir,"$handle.proof")
        for (part in listOf(f,File(f.path+".new"),File(f.path+".bak"))) {
            if (part.canonicalFile != part.absoluteFile) throw EvidenceException(EvidenceFault.corrupt)
            try { if (!OsConstants.S_ISREG(Os.lstat(part.path).st_mode)) throw EvidenceException(EvidenceFault.corrupt) }
            catch (e: android.system.ErrnoException) { if (e.errno != OsConstants.ENOENT) throw EvidenceException(EvidenceFault.unavailable) }
        }
        return f
    }
    private fun <T> safe(body: () -> T): T = try { body() } catch (e: EvidenceException) { throw e }
    catch (_: UserNotAuthenticatedException) { throw EvidenceException(EvidenceFault.locked) }
    catch (_: KeyPermanentlyInvalidatedException) { throw EvidenceException(EvidenceFault.keyUnavailable) }
    catch (_: AEADBadTagException) { throw EvidenceException(EvidenceFault.corrupt) }
    catch (_: java.security.GeneralSecurityException) { throw EvidenceException(EvidenceFault.keyUnavailable) }
    catch (_: Exception) { throw EvidenceException(EvidenceFault.unavailable) }
    private fun key(create: Boolean): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (store.containsAlias(alias)) return store.getKey(alias,null) as? SecretKey ?: throw EvidenceException(EvidenceFault.keyUnavailable)
        // Never silently replace a lost key while ciphertext exists.
        if (!create || (dir.list()?.isNotEmpty() != false)) throw EvidenceException(EvidenceFault.keyUnavailable)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256).setRandomizedEncryptionRequired(true).build())
        }.generateKey()
    }
    private fun aad(handle: String) = "$alias|$handle".toByteArray(Charsets.UTF_8)
    private fun syncDir() {
        val fd = Os.open(dir.path,OsConstants.O_RDONLY,0)
        try { Os.fsync(fd) } finally { Os.close(fd) }
    }
    override fun insert(handle: String, bytes: ByteArray): Unit = safe {
        if (bytes.isEmpty() || bytes.size > ProtectedEvidence.MAX_RECORD) throw EvidenceException(EvidenceFault.invalid)
        val f = file(handle); if (listOf(f,File(f.path+".new"),File(f.path+".bak")).any { it.exists() }) throw EvidenceException(EvidenceFault.referenced)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding"); cipher.init(Cipher.ENCRYPT_MODE,key(true)); cipher.updateAAD(aad(handle))
        val iv = cipher.iv; if (iv.size != 12) throw EvidenceException(EvidenceFault.unavailable)
        val encrypted = byteArrayOf(1) + iv + cipher.doFinal(bytes)
        val atomic = AtomicFile(f); val stream = atomic.startWrite()
        try { stream.write(encrypted); stream.fd.sync(); atomic.finishWrite(stream) } catch (e: Exception) { atomic.failWrite(stream); throw e }
        syncDir()
        if (!read(handle).contentEquals(bytes)) throw EvidenceException(EvidenceFault.corrupt)
    }
    override fun read(handle: String): ByteArray = safe {
        val f = file(handle); if (!f.exists() && !File(f.path+".bak").exists()) throw EvidenceException(EvidenceFault.missing)
        val key = key(false)
        val data = AtomicFile(f).openRead().use { stream ->
            val buffer = ByteArray(8192); val result = java.io.ByteArrayOutputStream()
            while (true) { val n = stream.read(buffer); if (n < 0) break; if (result.size()+n > ProtectedEvidence.MAX_RECORD+29) throw EvidenceException(EvidenceFault.corrupt); result.write(buffer,0,n) }
            result.toByteArray()
        }
        if (data.size <= 29 || data[0] != 1.toByte()) throw EvidenceException(EvidenceFault.corrupt)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding"); cipher.init(Cipher.DECRYPT_MODE,key,GCMParameterSpec(128,data.copyOfRange(1,13))); cipher.updateAAD(aad(handle))
        cipher.doFinal(data.copyOfRange(13,data.size))
    }
    override fun remove(handle: String): Unit = safe {
        val f = file(handle); AtomicFile(f).delete(); syncDir()
        if (listOf(f,File(f.path+".new"),File(f.path+".bak")).any { it.exists() }) throw EvidenceException(EvidenceFault.unavailable)
    }
    override fun handles(limit: Int): List<String> = safe {
        val names = dir.list() ?: throw EvidenceException(EvidenceFault.unavailable)
        names.mapNotNull { name -> listOf(".proof", ".proof.new", ".proof.bak").firstOrNull { name.endsWith(it) }?.let { name.removeSuffix(it) } }
            .filter(EvidenceReference::isHandle).distinct().sorted().take(limit)
    }
}

/** Construct on the SQLite executor from the current ledger identity. */
internal fun nativeEvidenceLedger(db: SQLiteStorage, context: Context): EvidenceLedger {
    val id = db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")
    return EvidenceLedger(db,ProtectedEvidence(KeystoreEvidenceVault(context,id)))
}
