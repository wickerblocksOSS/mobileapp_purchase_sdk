package dev.storepurchases.android

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.system.Os
import android.system.OsConstants
import java.io.*
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal object PurchaseKEM {
    init { System.loadLibrary("wb_purchase_kem") }
    external fun exchange(seed: ByteArray, coins: ByteArray?, ciphertext: ByteArray, secret: ByteArray): Boolean
}

internal object LedgerEnvelope {
    private val rng = SecureRandom()
    private val domain = "dev.storepurchases/ledger/v1".toByteArray()
    fun random(n: Int) = ByteArray(n).also(rng::nextBytes)
    private fun hmac(key: ByteArray, input: ByteArray): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); doFinal(input) }

    // HKDF-SHA256, one output block. Bind the encapsulation to the authenticated header.
    fun transform(root: ByteArray, input: ByteArray, seal: Boolean): ByteArray {
        require(root.size == 96 && (seal || input.size >= 1116))
        val seed = root.copyOfRange(0,64)
        val local = root.copyOfRange(64,96)
        val coins = if (seal) random(32) else null
        val ct = if (seal) ByteArray(1088) else input.copyOfRange(0,1088)
        val nonce = if (seal) random(12) else input.copyOfRange(1088,1100)
        val shared = ByteArray(32)
        try {
            try {
                if (!PurchaseKEM.exchange(seed, coins, ct, shared)) throw IOException()
            } catch (_: LinkageError) { throw IOException() }
            val ikm = local + shared
            val prk = try { hmac(ByteArray(32), ikm) } finally { ikm.fill(0) }
            val key = try { hmac(prk, domain + ct + 1.toByte()) } finally { prk.fill(0) }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            try {
                cipher.init(if (seal) Cipher.ENCRYPT_MODE else Cipher.DECRYPT_MODE,
                    SecretKeySpec(key,"AES"), GCMParameterSpec(128,nonce))
            } finally { key.fill(0) }
            cipher.updateAAD(domain + ct)
            return if (seal) ct + nonce + cipher.doFinal(input)
                else cipher.doFinal(input,1100,input.size-1100)
        } finally { seed.fill(0); local.fill(0); coins?.fill(0); shared.fill(0) }
    }
}

/** One process owns the in-memory ledger until close. Only sealed bytes reach disk. */
internal class SealedLedger(private val path: File) : Closeable {
    private val magic = "WBPSK001".toByteArray()
    private val alias = "dev.storepurchases.ledger.v1"
    private val temp = File(path.path + ".new")
    private val lock = RandomAccessFile(path.path + ".lock","rw")
    private lateinit var key: SecretKey
    override fun close() = lock.close()

    fun load(): ByteArray? {
        if (lock.channel.tryLock() == null) throw StorageException(StorageFault.busy)
        if (listOf("-wal","-shm","-journal").any { File(path.path+it).exists() })
            throw StorageException(StorageFault.corrupt)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = path.exists()
        key = if (store.containsAlias(alias)) store.getKey(alias,null) as? SecretKey ?: throw IOException()
        else {
            if (existing) throw IOException()
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES,"AndroidKeyStore").apply {
                init(KeyGenParameterSpec.Builder(alias,KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256).setRandomizedEncryptionRequired(true).build())
            }.generateKey()
        }
        if (!existing) return null
        val data = path.readBytes()
        if (data.size < 1248 || !data.copyOfRange(0,8).contentEquals(magic)) throw StorageException(StorageFault.corrupt)
        val wrap = Cipher.getInstance("AES/GCM/NoPadding")
        wrap.init(Cipher.DECRYPT_MODE,key,GCMParameterSpec(128,data.copyOfRange(8,20)))
        wrap.updateAAD(magic)
        val root = wrap.doFinal(data,20,112)
        return try { LedgerEnvelope.transform(root,data.copyOfRange(132,data.size),false) }
            finally { root.fill(0) }
    }

    fun save(plain: ByteArray) {
        val root = LedgerEnvelope.random(96)
        try {
            val wrap = Cipher.getInstance("AES/GCM/NoPadding")
            wrap.init(Cipher.ENCRYPT_MODE,key)
            wrap.updateAAD(magic)
            val wrapped = wrap.doFinal(root)
            check(wrap.iv.size == 12 && wrapped.size == 112)
            val encrypted = LedgerEnvelope.transform(root,plain,true)
            if (temp.exists() && !temp.delete()) throw IOException()
            if (!temp.createNewFile()) throw IOException()
            FileOutputStream(temp).use {
                it.write(magic); it.write(wrap.iv); it.write(wrapped); it.write(encrypted); it.fd.sync()
            }
            Os.rename(temp.path,path.path)
            val fd = Os.open(path.parentFile!!.path,OsConstants.O_RDONLY,0)
            try { Os.fsync(fd) } finally { Os.close(fd) }
        } finally { root.fill(0); plain.fill(0) }
    }
}
