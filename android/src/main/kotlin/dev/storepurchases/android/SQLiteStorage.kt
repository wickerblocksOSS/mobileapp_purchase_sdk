package dev.storepurchases.android

import android.content.Context
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.database.sqlite.SQLiteDatabaseLockedException
import android.database.sqlite.SQLiteFullException
import android.database.sqlite.SQLiteException
import android.database.sqlite.SQLiteConstraintException
import android.os.Looper
import java.io.*
import java.util.UUID
import java.util.concurrent.Executors

internal enum class StorageFault { path, busy, full, corrupt, unsupportedSchema, io, migration, constraint }
internal class StorageException(val fault: StorageFault) : Exception(fault.name)
internal data class StorageSnapshot(val state: String, val schemaVersion: Int? = null, val reason: StorageFault? = null) {
    fun wire(): Map<String, Any?> = mapOf("state" to state, "schemaVersion" to schemaVersion, "reason" to reason?.name)
}

/** Fixed path under the application's no-backup directory. No external handles. */
internal object PrivateLedgerPath {
    fun resolve(root: File): File {
        val base = root.canonicalFile
        val dir = File(base, "store_purchases")
        checkPath(dir, directory = true)
        if (!dir.isDirectory && !dir.mkdir() && !dir.isDirectory) throw StorageException(StorageFault.path)
        checkPath(dir, directory = true)
        val file = File(dir, "ledger.sqlite")
        for (suffix in listOf("", ".lock", ".new", "-wal", "-shm", "-journal")) checkPath(File(file.path + suffix), directory = false)
        return file
    }
    // canonicalFile alone may fail to detect a dangling symlink. lstat is available on API 24.
    private fun checkPath(file: File, directory: Boolean) {
        try {
            val stat = android.system.Os.lstat(file.path)
            val expected = if (directory) android.system.OsConstants.S_ISDIR(stat.st_mode) else android.system.OsConstants.S_ISREG(stat.st_mode)
            if (!expected || file.canonicalFile != file.absoluteFile) throw StorageException(StorageFault.path)
        } catch (e: android.system.ErrnoException) {
            if (e.errno != android.system.OsConstants.ENOENT) throw StorageException(StorageFault.path)
        }
    }
}

/** Process-shared serial writer. Android workers will use this same entry point, not a Flutter channel. */
internal class SQLiteStorage(private val root: () -> File, private val migration1Statements: List<String> = listOf(MIGRATION_1), private val migration2Statements: List<String> = LedgerSchema.statements, private val migration3Statements: List<String> = LedgerSchema.version3, private val migration4Statements: List<String> = LedgerSchema.version4, private val migration5Statements: List<String> = LedgerSchema.version5, private val migration6Statements: List<String> = LedgerSchema.version6, private val migration7Statements: List<String> = LedgerSchema.version7, private val migration8Statements: List<String> = LedgerSchema.version8) {
    companion object {
        const val APPLICATION_ID = 1347634251
        const val SCHEMA_VERSION = 8
        const val MIGRATION_1 = "CREATE TABLE sdk_meta (key TEXT NOT NULL PRIMARY KEY, value TEXT NOT NULL)"
        private var instance: SQLiteStorage? = null
        @Synchronized fun shared(context: Context): SQLiteStorage {
            val app = context.applicationContext
            return instance ?: SQLiteStorage({ app.noBackupFilesDir }).also { instance = it }
        }
    }
    private val executor = Executors.newSingleThreadExecutor { task -> Thread(task, "psdk-sqlite").apply { isDaemon = true } }
    @Volatile private var state = StorageSnapshot("uninitialized")
    private var database: SQLiteDatabase? = null
    private var ownerThread: Thread? = null
    private var sealed: SealedLedger? = null
    private var configured = false
    fun snapshot() = state
    private fun offMain() { check(Thread.currentThread() == ownerThread && Looper.myLooper() != Looper.getMainLooper()) }
    private fun schedule(body: () -> Unit) = executor.execute { ownerThread = Thread.currentThread(); offMain(); body() }
    fun initialize(done: (StorageSnapshot) -> Unit) = schedule {
        state = try {
            if (database == null) open()
            StorageSnapshot("ready", SCHEMA_VERSION)
        } catch (e: Exception) {
            closeConnection()
            StorageSnapshot("blocked", reason = classify(e))
        }
        done(state)
    }
    fun <T> perform(body: (SQLiteStorage) -> T, done: (Result<T>) -> Unit) = schedule {
        val outcome = try { Result.success(body(this)) } catch (e: Exception) {
            val fault = classify(e)
            if (e !is EvidenceException && (fault == StorageFault.corrupt || fault == StorageFault.full || fault == StorageFault.io)) {
                closeConnection(); state = StorageSnapshot("blocked", reason = fault)
            }
            Result.failure(e)
        }
        done(outcome)
    }
    fun close(done: () -> Unit) = schedule { closeConnection(); state = StorageSnapshot("uninitialized"); done() }
    private fun closeConnection() { offMain(); val db = database; database = null; configured = false; try { db?.close() } catch (_: SQLiteException) { /* preserve file */ }; runCatching { sealed?.close() }; sealed = null }
    private fun classify(e: Exception) = when (e) {
        is StorageException -> e.fault
        is SQLiteDatabaseCorruptException -> StorageFault.corrupt
        is SQLiteDatabaseLockedException -> StorageFault.busy
        is SQLiteConstraintException -> StorageFault.constraint
        is SQLiteFullException -> StorageFault.full
        else -> StorageFault.io
    }
    private fun open() {
        offMain()
        val path = PrivateLedgerPath.resolve(root())
        // Android's default corruption handler can delete corrupt databases. Never use it.
        val preserve = DatabaseErrorHandler { _ -> /* fail closed; keep database and sidecars */ }
        val vault = SealedLedger(path)
        sealed = vault
        val image = vault.load()
        val db = SQLiteDatabase.openDatabase(":memory:", null,
            SQLiteDatabase.OPEN_READWRITE or SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS, preserve)
        database = db
        exec("PRAGMA temp_store=MEMORY")
        if (scalar("PRAGMA temp_store") != "2") throw StorageException(StorageFault.io)
        if (image != null) {
            db.setForeignKeyConstraintsEnabled(false)
            try { transaction { restore(image) } } finally { image.fill(0) }
        }
        integrity(); transaction { validateHeader(image == null) }
        db.setForeignKeyConstraintsEnabled(true)
        if (scalar("PRAGMA busy_timeout=3000") != "3000") throw StorageException(StorageFault.io)
        exec("PRAGMA synchronous=FULL")
        if (scalar("PRAGMA journal_mode") != "memory" || scalar("PRAGMA foreign_keys") != "1") throw StorageException(StorageFault.io)
        configured = true
        transaction {
            validateHeader(true)
            if (scalar("PRAGMA user_version") == "0") {
                migration1Statements.forEach(::exec)
                exec("INSERT INTO sdk_meta VALUES ('schema_version','1'),('ledger_id','${UUID.randomUUID()}'),('revision','0')")
                exec("PRAGMA application_id=$APPLICATION_ID")
                exec("PRAGMA user_version=1")
            }
            if (scalar("PRAGMA user_version") == "1") {
                validateHeader(false)
                migration2Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='2' WHERE key='schema_version'")
                exec("PRAGMA user_version=2")
            }
            if (scalar("PRAGMA user_version") == "2") {
                validateHeader(false)
                migration3Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='3' WHERE key='schema_version'")
                exec("PRAGMA user_version=3")
            }
            if (scalar("PRAGMA user_version") == "3") {
                validateHeader(false)
                migration4Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='4' WHERE key='schema_version'")
                exec("PRAGMA user_version=4")
            }
            if (scalar("PRAGMA user_version") == "4") {
                validateHeader(false)
                migration5Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='5' WHERE key='schema_version'")
                exec("PRAGMA user_version=5")
            }
            if (scalar("PRAGMA user_version") == "5") {
                validateHeader(false)
                migration6Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='6' WHERE key='schema_version'")
                exec("PRAGMA user_version=6")
            }
            if (scalar("PRAGMA user_version") == "6") {
                validateHeader(false)
                migration7Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='7' WHERE key='schema_version'")
                exec("PRAGMA user_version=7")
            }
            if (scalar("PRAGMA user_version") == "7") {
                validateHeader(false)
                migration8Statements.forEach(::exec)
                exec("UPDATE sdk_meta SET value='8' WHERE key='schema_version'")
                exec("PRAGMA user_version=8")
            }
            validateHeader(false)
        }
        integrity()
    }
    private fun tables() = rows("SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' ORDER BY name",
        emptyArray(),1024).map { it[0]!! }

    private fun snapshotBytes(): ByteArray {
        val bytes = ByteArrayOutputStream()
        DataOutputStream(bytes).use { out ->
            out.writeInt(SCHEMA_VERSION)
            for (name in tables()) {
                out.writeUTF(name)
                requireDb().rawQuery("SELECT * FROM $name ORDER BY rowid",null).use { c ->
                    out.writeInt(c.columnCount)
                    while (c.moveToNext()) {
                        out.writeBoolean(true)
                        for (i in 0 until c.columnCount) {
                            val field = c.getString(i)?.toByteArray()
                            out.writeInt(field?.size ?: -1)
                            if (field != null) out.write(field)
                        }
                    }
                    out.writeBoolean(false)
                }
            }
        }
        return bytes.toByteArray()
    }

    // Only compiled schema names reach SQL. Recreate write-time triggers after all rows.
    private fun restore(bytes: ByteArray) {
        val input = DataInputStream(ByteArrayInputStream(bytes))
        if (input.readInt() != SCHEMA_VERSION) throw StorageException(StorageFault.unsupportedSchema)
        val schema = migration1Statements + migration2Statements + migration3Statements + migration4Statements +
            migration5Statements + migration6Statements + migration7Statements + migration8Statements
        val (tables, other) = schema.partition { it.startsWith("CREATE TABLE ") }
        tables.forEach(::exec)
        for (name in this.tables()) {
            if (input.readUTF() != name) throw IOException()
            val count = requireDb().rawQuery("SELECT * FROM $name LIMIT 0",null).use { it.columnCount }
            if (input.readInt() != count) throw IOException()
            val sql = "INSERT INTO $name VALUES(" + List(count) { "?" }.joinToString(",") + ")"
            while (input.readBoolean()) {
                execute(sql, Array(count) {
                    val n = input.readInt()
                    if (n == -1) null else {
                        if (n !in 0..input.available()) throw IOException()
                        String(ByteArray(n).also { input.readFully(it) },Charsets.UTF_8)
                    }
                })
            }
        }
        if (input.available() != 0) throw IOException()
        other.forEach(::exec)
        exec("PRAGMA application_id=$APPLICATION_ID")
        exec("PRAGMA user_version=$SCHEMA_VERSION")
    }

    private fun validateHeader(allowEmpty: Boolean) {
        val version = scalar("PRAGMA user_version")
        val identity = scalar("PRAGMA application_id")
        if (allowEmpty && version == "0" && identity == "0") {
            if (scalar("SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'") != "0") throw StorageException(StorageFault.unsupportedSchema)
            return
        }
        if (version !in setOf("1", "2", "3", "4", "5", "6", "7", "8") || identity != APPLICATION_ID.toString()) throw StorageException(StorageFault.unsupportedSchema)
        val expected = listOf(MIGRATION_1) + (if (version != "1") LedgerSchema.statements else emptyList()) + (if (version in setOf("3", "4", "5", "6", "7", "8")) LedgerSchema.version3 else emptyList()) + (if (version in setOf("4", "5", "6", "7", "8")) LedgerSchema.version4 else emptyList()) + (if (version in setOf("5", "6", "7", "8")) LedgerSchema.version5 else emptyList()) + (if (version in setOf("6", "7", "8")) LedgerSchema.version6 else emptyList()) + (if (version in setOf("7", "8")) LedgerSchema.version7 else emptyList()) + (if (version == "8") LedgerSchema.version8 else emptyList())
        val actual = rows("SELECT sql FROM sqlite_master WHERE name NOT GLOB 'sqlite_*' ORDER BY name", emptyArray(), expected.size + 1).map { it[0] ?: "" }
        if (actual.sorted() != expected.sorted() || scalar("SELECT count(*) FROM sdk_meta") != "3" ||
            scalar("SELECT value FROM sdk_meta WHERE key='schema_version'") != version) throw StorageException(StorageFault.corrupt)
        val id = scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")
        if (runCatching { UUID.fromString(id).toString() }.getOrNull() != id ||
            (scalar("SELECT value FROM sdk_meta WHERE key='revision'").toLongOrNull() ?: -1) < 0) throw StorageException(StorageFault.corrupt)
    }
    private fun integrity() {
        if (scalar("PRAGMA integrity_check") != "ok") throw StorageException(StorageFault.corrupt)
        requireDb().rawQuery("PRAGMA foreign_key_check", null).use { if (it.moveToFirst()) throw StorageException(StorageFault.corrupt) }
    }
    private fun requireDb(): SQLiteDatabase { offMain(); return database ?: throw StorageException(StorageFault.io) }
    fun exec(sql: String) { requireDb().execSQL(sql) }
    fun scalar(sql: String): String = requireDb().rawQuery(sql, null).use {
        if (!it.moveToFirst() || it.isNull(0)) throw StorageException(StorageFault.corrupt)
        val value = it.getString(0)
        if (it.moveToNext()) throw StorageException(StorageFault.corrupt)
        value
    }
    fun execute(sql: String, args: Array<out String?>) {
        val db = requireDb()
        if (configured && !db.inTransaction()) transaction { db.execSQL(sql, args) }
        else db.execSQL(sql, args)
    }
    // Read parameters are non-null strings (Android rawQuery selectionArgs).
    fun rows(sql: String, args: Array<String>, limit: Int): List<List<String?>> {
        if (limit !in 1..1024) throw StorageException(StorageFault.constraint)
        return requireDb().rawQuery(sql, args).use { cursor ->
            val result = mutableListOf<List<String?>>()
            if (cursor.moveToFirst()) do {
                if (result.size >= limit) throw StorageException(StorageFault.constraint)
                result.add((0 until cursor.columnCount).map { i -> if (cursor.isNull(i)) null else cursor.getString(i) })
            } while (cursor.moveToNext())
            result
        }
    }
    fun transaction(body: () -> Unit) {
        val db = requireDb()
        val outer = configured && !db.inTransaction()
        val before = if (outer) scalar("SELECT total_changes()") else null
        db.beginTransactionNonExclusive()
        try {
            // Pin and verify the primary writer on every write transaction.
            if (configured && (scalar("PRAGMA busy_timeout=3000") != "3000" || scalar("PRAGMA synchronous") != "2" || scalar("PRAGMA foreign_keys") != "1")) throw StorageException(StorageFault.io)
            body(); db.setTransactionSuccessful()
        }
        finally {
            try { db.endTransaction() } catch (e: Exception) {
                closeConnection(); state = StorageSnapshot("blocked", reason = classify(e)); throw e
            }
        }
        if (outer) {
            try {
                if (before != scalar("SELECT total_changes()")) checkNotNull(sealed).save(snapshotBytes())
            }
            catch (e: Exception) {
                closeConnection()
                state = StorageSnapshot("blocked", reason = StorageFault.io)
                throw StorageException(StorageFault.io)
            }
        }
    }
}
