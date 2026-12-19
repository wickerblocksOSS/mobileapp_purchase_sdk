import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite // Linux host qualification only
#endif

/// Safe diagnostic categories; never report SQLite messages, SQL or file paths.
enum StorageFault: String, Error { case path, busy, full, corrupt, unsupportedSchema, io, migration, constraint }
struct StorageSnapshot {
    let state: String
    let version: Int?
    let fault: StorageFault?
    var wire: [String: Any] {
        ["state": state, "schemaVersion": version as Any? ?? NSNull(), "reason": fault?.rawValue as Any? ?? NSNull()]
    }
    static let idle = StorageSnapshot(state: "uninitialized", version: nil, fault: nil)
}

/// Fixed private path. No app-supplied filename, shared directory or connection.
enum PrivateLedgerPath {
    static func resolve(root: URL) throws -> URL {
        let fm = FileManager.default
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let dir = base.appendingPathComponent("store_purchases", isDirectory: true)
        try check(dir, type: .typeDirectory)
        if !fm.fileExists(atPath: dir.path) {
            do { try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            catch { guard fm.fileExists(atPath: dir.path) else { throw error } }
        }
        try check(dir, type: .typeDirectory)
        #if os(iOS)
        var excluded = dir
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        #endif
        let file = dir.appendingPathComponent("ledger.sqlite")
        for suffix in ["", ".new", ".lock", "-wal", "-shm", "-journal"] {
            try check(URL(fileURLWithPath: file.path + suffix), type: .typeRegular)
        }
        return file
    }
    private static func check(_ url: URL, type: FileAttributeType) throws {
        let fm = FileManager.default
        // Also rejects dangling symlinks (fileExists alone does not).
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { throw StorageFault.path }
        if fm.fileExists(atPath: url.path) {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == type else { throw StorageFault.path }
        }
    }
}

/// All access is serialized off the main thread. Connection never leaves this executor.
/// Internal SQL only; no public arbitrary SQL API.
final class SQLiteStorage {
    static let shared = SQLiteStorage(root: {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    })
    static let applicationId = 1347634251 // 0x5053444b (PSDK)
    static let schemaVersion = 8
    static let migration1 = "CREATE TABLE sdk_meta (key TEXT NOT NULL PRIMARY KEY, value TEXT NOT NULL)"
    private let queue = DispatchQueue(label: "dev.storepurchases.sqlite", qos: .utility)
    private let root: () throws -> URL
    private let migration1Statements: [String]
    private let migration2Statements: [String]
    private let migration3Statements: [String]
    private let migration4Statements: [String]
    private let migration5Statements: [String]
    private let migration6Statements: [String]
    private let migration7Statements: [String]
    private let migration8Statements: [String]
    private let stateLock = NSLock()
    private var state = StorageSnapshot.idle
    #if os(iOS)
    private var vault: SealedLedger?
    private var readyForWrites = false
    #endif
    private var db: OpaquePointer?
    init(root: @escaping () throws -> URL, migration1Statements: [String] = [SQLiteStorage.migration1], migration2Statements: [String] = LedgerSchema.statements, migration3Statements: [String] = LedgerSchema.version3, migration4Statements: [String] = LedgerSchema.version4, migration5Statements: [String] = LedgerSchema.version5, migration6Statements: [String] = LedgerSchema.version6, migration7Statements: [String] = LedgerSchema.version7, migration8Statements: [String] = LedgerSchema.version8) { self.root = root; self.migration1Statements = migration1Statements; self.migration2Statements = migration2Statements; self.migration3Statements = migration3Statements; self.migration4Statements = migration4Statements; self.migration5Statements = migration5Statements; self.migration6Statements = migration6Statements; self.migration7Statements = migration7Statements; self.migration8Statements = migration8Statements }
    deinit {
        // Last reference cannot disappear while a queued operation retains self.
        if let db = db { let address = UInt(bitPattern: db); queue.async { sqlite3_close_v2(OpaquePointer(bitPattern: address)) } }
    }
    func snapshot() -> StorageSnapshot { stateLock.lock(); defer { stateLock.unlock() }; return state }
    private func publish(_ value: StorageSnapshot) { stateLock.lock(); state = value; stateLock.unlock() }
    /// Completion runs on executor; plugin marshals back to platform thread.
    func initialize(_ done: @escaping (StorageSnapshot) -> Void) {
        queue.async {
            do {
                if self.db == nil { try self.open() }
                let value = StorageSnapshot(state: "ready", version: Self.schemaVersion, fault: nil)
                self.publish(value); done(value)
            } catch {
                self.closeConnection()
                let value = StorageSnapshot(state: "blocked", version: nil, fault: (error as? StorageFault) ?? .io)
                self.publish(value); done(value)
            }
        }
    }
    // Internal test/worker seam; operations cannot retain or expose the SQLite handle.
    func perform<T>(_ body: @escaping (SQLiteStorage) throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            do { completion(.success(try body(self))) }
            catch {
                if let fault = error as? StorageFault, [.corrupt, .full, .io].contains(fault) {
                    self.closeConnection(); self.publish(StorageSnapshot(state: "blocked", version: nil, fault: fault))
                }
                completion(.failure(error))
            }
        }
    }
    func close(_ done: @escaping () -> Void) { queue.async { self.closeConnection(); self.publish(.idle); done() } }
    private func checkThread() { dispatchPrecondition(condition: .onQueue(queue)); precondition(!Thread.isMainThread) }
    private func closeConnection() { checkThread(); if let db = db { sqlite3_close_v2(db) }; db = nil
        #if os(iOS)
        readyForWrites = false
        vault = nil
        #endif
    }
    private func fault(_ rc: Int32) -> StorageFault {
        switch rc & 255 {
        case SQLITE_CONSTRAINT: return .constraint
        case SQLITE_BUSY, SQLITE_LOCKED: return .busy
        case SQLITE_FULL: return .full
        case SQLITE_CORRUPT, SQLITE_NOTADB: return .corrupt
        default: return .io
        }
    }
    private func open() throws {
        checkThread()
        let path = try PrivateLedgerPath.resolve(root: root())
        var connection: OpaquePointer?
        #if os(iOS)
        let store = try SealedLedger(path)
        vault = store
        let image = try store.load()
        let location = ":memory:"
        #else
        // Linux schema fixture runner.
        let location = path.path
        #endif
        let rc = sqlite3_open_v2(location, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let connection = connection else { if let c = connection { sqlite3_close_v2(c) }; throw fault(rc) }
        db = connection
        guard sqlite3_busy_timeout(connection, 3000) == SQLITE_OK else { throw StorageFault.io }
        #if os(iOS)
        try exec("PRAGMA temp_store=MEMORY")
        try exec("PRAGMA foreign_keys=OFF")
        guard try scalar("PRAGMA temp_store") == "2", try scalar("PRAGMA journal_mode=MEMORY") == "memory" else { throw StorageFault.io }
        if let image = image {
            try transaction { try restore(image) }
            try validateHeader(allowEmpty: false)
        }
        try integrity()
        readyForWrites = true
        #else
        try integrity()
        try transaction { try validateHeader(allowEmpty: true) }
        guard try scalar("PRAGMA journal_mode=WAL") == "wal" else { throw StorageFault.io }
        #endif
        try exec("PRAGMA foreign_keys=ON")
        try exec("PRAGMA synchronous=FULL")
        guard try scalar("PRAGMA foreign_keys") == "1", try scalar("PRAGMA synchronous") == "2" else { throw StorageFault.io }
        try transaction {
            // Re-read under write lock: another process might have migrated.
            try validateHeader(allowEmpty: true)
            if try scalar("PRAGMA user_version") == "0" {
                for sql in migration1Statements { try exec(sql) }
                try exec("INSERT INTO sdk_meta VALUES ('schema_version','1'),('ledger_id','\(UUID().uuidString.lowercased())'),('revision','0')")
                try exec("PRAGMA application_id=\(Self.applicationId)")
                try exec("PRAGMA user_version=1")
            }
            if try scalar("PRAGMA user_version") == "1" {
                try validateHeader(allowEmpty: false)
                for sql in migration2Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='2' WHERE key='schema_version'")
                try exec("PRAGMA user_version=2")
            }
            if try scalar("PRAGMA user_version") == "2" {
                try validateHeader(allowEmpty: false)
                for sql in migration3Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='3' WHERE key='schema_version'")
                try exec("PRAGMA user_version=3")
            }
            if try scalar("PRAGMA user_version") == "3" {
                try validateHeader(allowEmpty: false)
                for sql in migration4Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='4' WHERE key='schema_version'")
                try exec("PRAGMA user_version=4")
            }
            if try scalar("PRAGMA user_version") == "4" {
                try validateHeader(allowEmpty: false)
                for sql in migration5Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='5' WHERE key='schema_version'")
                try exec("PRAGMA user_version=5")
            }
            if try scalar("PRAGMA user_version") == "5" {
                try validateHeader(allowEmpty: false)
                for sql in migration6Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='6' WHERE key='schema_version'")
                try exec("PRAGMA user_version=6")
            }
            if try scalar("PRAGMA user_version") == "6" {
                try validateHeader(allowEmpty: false)
                for sql in migration7Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='7' WHERE key='schema_version'")
                try exec("PRAGMA user_version=7")
            }
            if try scalar("PRAGMA user_version") == "7" {
                try validateHeader(allowEmpty: false)
                for sql in migration8Statements { try exec(sql) }
                try exec("UPDATE sdk_meta SET value='8' WHERE key='schema_version'")
                try exec("PRAGMA user_version=8")
            }
            try validateHeader(allowEmpty: false)
        }
        try integrity()
    }
    #if os(iOS)
    private struct Image: Codable {
        let version: Int
        let tables: [String: [[String?]]]
    }

    private func tableNames() throws -> [String] {
        try rows("SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' ORDER BY name", [], limit: 1024)
            .compactMap { $0[0] }
    }

    private func snapshotBytes() throws -> Data {
        var tables: [String: [[String?]]] = [:]
        for name in try tableNames() {
            let stmt = try prepared("SELECT * FROM \(name) ORDER BY rowid", [])
            defer { sqlite3_finalize(stmt) }
            var records = [[String?]]()
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw fault(rc) }
                records.append((0..<sqlite3_column_count(stmt)).map { i in
                    sqlite3_column_text(stmt,i).map { String(cString: $0) }
                })
            }
            tables[name] = records
        }
        return try JSONEncoder().encode(Image(version: Self.schemaVersion, tables: tables))
    }

    private func restore(_ data: Data) throws {
        let image = try JSONDecoder().decode(Image.self, from: data)
        guard image.version == Self.schemaVersion else { throw StorageFault.unsupportedSchema }
        let groups = [migration1Statements, migration2Statements, migration3Statements, migration4Statements,
                      migration5Statements, migration6Statements, migration7Statements, migration8Statements]
        let schema = groups.flatMap { $0 }
        for sql in schema where sql.hasPrefix("CREATE TABLE ") { try exec(sql) }
        let names = try tableNames()
        guard Set(names) == Set(image.tables.keys) else { throw StorageFault.corrupt }
        for name in names {
            guard let records = image.tables[name] else { throw StorageFault.corrupt }
            let stmt = try prepared("SELECT * FROM \(name) LIMIT 0", [])
            let count = Int(sqlite3_column_count(stmt))
            sqlite3_finalize(stmt)
            let params = Array(repeating: "?", count: count).joined(separator: ",")
            for row in records {
                guard row.count == count else { throw StorageFault.corrupt }
                try execute("INSERT INTO \(name) VALUES(\(params))", row)
            }
        }
        for sql in schema where !sql.hasPrefix("CREATE TABLE ") { try exec(sql) }
        try exec("PRAGMA application_id=\(Self.applicationId)")
        try exec("PRAGMA user_version=\(Self.schemaVersion)")
    }
    #endif

    private func validateHeader(allowEmpty: Bool) throws {
        let version = try scalar("PRAGMA user_version")
        let identity = try scalar("PRAGMA application_id")
        if allowEmpty && version == "0" && identity == "0" {
            guard try scalar("SELECT count(*) FROM sqlite_master WHERE name NOT GLOB 'sqlite_*'") == "0" else { throw StorageFault.unsupportedSchema }
            return
        }
        guard ["1", "2", "3", "4", "5", "6", "7", "8"].contains(version), identity == String(Self.applicationId) else { throw StorageFault.unsupportedSchema }
        let expected = [Self.migration1] + (version != "1" ? LedgerSchema.statements : []) + (["3", "4", "5", "6", "7", "8"].contains(version) ? LedgerSchema.version3 : []) + (["4", "5", "6", "7", "8"].contains(version) ? LedgerSchema.version4 : []) + (["5", "6", "7", "8"].contains(version) ? LedgerSchema.version5 : []) + (["6", "7", "8"].contains(version) ? LedgerSchema.version6 : []) + (["7", "8"].contains(version) ? LedgerSchema.version7 : []) + (version == "8" ? LedgerSchema.version8 : [])
        let actual = try rows("SELECT sql FROM sqlite_master WHERE name NOT GLOB 'sqlite_*' ORDER BY name", [], limit: expected.count + 1).map { $0[0] ?? "" }
        guard actual.sorted() == expected.sorted(), try scalar("SELECT count(*) FROM sdk_meta") == "3" else { throw StorageFault.corrupt }
        guard try scalar("SELECT value FROM sdk_meta WHERE key='schema_version'") == version,
              UUID(uuidString: try scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")) != nil,
              let revision = Int64(try scalar("SELECT value FROM sdk_meta WHERE key='revision'")), revision >= 0 else { throw StorageFault.corrupt }
    }
    private func integrity() throws {
        guard try scalar("PRAGMA integrity_check") == "ok" else { throw StorageFault.corrupt }
        guard let db = db else { throw StorageFault.io }
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "PRAGMA foreign_key_check", -1, &statement, nil)
        guard rc == SQLITE_OK, let statement = statement else { if let s = statement { sqlite3_finalize(s) }; throw fault(rc) }
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_DONE else { throw step == SQLITE_ROW ? StorageFault.corrupt : fault(step) }
    }
    func exec(_ sql: String) throws {
        checkThread(); guard let db = db else { throw StorageFault.io }
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        if rc != SQLITE_OK { throw fault(rc) }
    }
    func scalar(_ sql: String) throws -> String {
        checkThread(); guard let db = db else { throw StorageFault.io }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt = stmt else { if let s = stmt { sqlite3_finalize(s) }; throw fault(rc) }
        defer { sqlite3_finalize(stmt) }
        let step = sqlite3_step(stmt)
        guard step == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else { throw step == SQLITE_DONE ? StorageFault.corrupt : fault(step) }
        let text = String(cString: value)
        let next = sqlite3_step(stmt)
        guard next == SQLITE_DONE else { throw next == SQLITE_ROW ? StorageFault.corrupt : fault(next) }
        return text
    }
    // Bind every data argument; no user values are interpolated in repository SQL.
    private func prepared(_ sql: String, _ args: [String?]) throws -> OpaquePointer {
        checkThread(); guard let db = db else { throw StorageFault.io }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt = stmt else { if let stmt = stmt { sqlite3_finalize(stmt) }; throw fault(rc) }
        do {
            guard sqlite3_bind_parameter_count(stmt) == Int32(args.count) else { throw StorageFault.constraint }
            for (i, arg) in args.enumerated() {
                let code: Int32
                if let arg = arg { guard !arg.contains("\0") else { throw StorageFault.constraint }; code = sqlite3_bind_text(stmt, Int32(i+1), arg, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                else { code = sqlite3_bind_null(stmt, Int32(i+1)) }
                guard code == SQLITE_OK else { throw fault(code) }
            }
            return stmt
        } catch { sqlite3_finalize(stmt); throw error }
    }
    func execute(_ sql: String, _ args: [String?]) throws {
        #if os(iOS)
        checkThread()
        if readyForWrites, let db = db, sqlite3_get_autocommit(db) != 0 {
            try transaction { try execute(sql, args) }
            return
        }
        #endif
        let stmt = try prepared(sql, args); defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt); guard rc == SQLITE_DONE else { throw fault(rc) }
    }
    func rows(_ sql: String, _ args: [String?], limit: Int) throws -> [[String?]] {
        guard limit > 0 && limit <= 1024 else { throw StorageFault.constraint }
        let stmt = try prepared(sql, args); defer { sqlite3_finalize(stmt) }
        var result = [[String?]]()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return result }
            guard rc == SQLITE_ROW else { throw fault(rc) }
            guard result.count < limit else { throw StorageFault.constraint }
            result.append((0..<sqlite3_column_count(stmt)).map { i in sqlite3_column_text(stmt,i).map { String(cString: $0) } })
        }
    }
    func transaction(_ body: () throws -> Void) throws {
        #if os(iOS)
        let before = try scalar("SELECT total_changes()")
        #endif
        try exec("BEGIN IMMEDIATE")
        do { try body(); try exec("COMMIT") }
        catch {
            if let db = db, sqlite3_get_autocommit(db) == 0 {
                do { try exec("ROLLBACK") } catch { closeConnection(); publish(StorageSnapshot(state: "blocked", version: nil, fault: .io)) }
            }
            throw error
        }
        #if os(iOS)
        if readyForWrites {
            do {
                if try scalar("SELECT total_changes()") != before {
                    guard let store = vault else { throw StorageFault.io }
                    try store.save(snapshotBytes())
                }
            } catch {
                closeConnection()
                publish(StorageSnapshot(state: "blocked", version: nil, fault: .io))
                throw StorageFault.io
            }
        }
        #endif
    }
}
