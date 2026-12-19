import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// Only safe categories escape the evidence layer. No native error text or proof bytes.
enum EvidenceFault: String, Error { case invalid, missing, locked, keyUnavailable, corrupt, mismatch, unavailable, referenced }

struct EvidenceBinding {
    let contextId: String, appId: String, provider: String, environment: String, subjectRef: String, identityDigest: String
    let products: [String]
    func prefix() throws -> Data {
        let values = [contextId, appId, provider, environment, subjectRef, identityDigest]
        guard values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 && !$0.contains("\0") }),
              ["apple", "google"].contains(provider), ["production", "test", "xcode"].contains(environment),
              environment != "xcode" || provider == "apple",
              EvidenceReference.isDigest(identityDigest), (1...128).contains(products.count),
              products.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 && !$0.contains("\0") }),
              Set(products.map { Data($0.utf8) }).count == products.count else { throw EvidenceFault.invalid }
        var data = Data("psdk-evidence-v1|".utf8)
        for value in values + [String(products.count)] + products.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            data.append(contentsOf: "\(value.utf8.count):".utf8); data.append(contentsOf: value.utf8)
        }
        return data
    }
}
struct EvidenceReference: Equatable {
    let handle: String, digest: String
    static func isDigest(_ s: String) -> Bool { s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    static func isHandle(_ s: String) -> Bool { UUID(uuidString: s)?.uuidString.lowercased() == s }
    init(handle: String, digest: String) throws {
        guard Self.isHandle(handle), Self.isDigest(digest) else { throw EvidenceFault.invalid }
        self.handle = handle; self.digest = digest
    }
    init(wire: String) throws {
        let parts = wire.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "ev1" else { throw EvidenceFault.invalid }
        try self.init(handle: String(parts[1]), digest: String(parts[2]))
    }
    var wire: String { "ev1:\(handle):\(digest)" }
}
protocol EvidenceVault {
    func insert(_ handle: String, bytes: Data) throws
    func read(_ handle: String) throws -> Data
    func remove(_ handle: String) throws
    func handles(limit: Int) throws -> [String]
}

/// Immutable protected records. Evidence integrity is not current storefront validity.
/// No channel exposure. Caller must verify signed native claims before persistence.
final class ProtectedEvidence {
    static let maxProof = 48 * 1024
    static let maxRecord = 120 * 1024
    private let vault: EvidenceVault
    private let sha256: (Data) throws -> String
    init(vault: EvidenceVault, sha256: @escaping (Data) throws -> String) { self.vault = vault; self.sha256 = sha256 }
    #if canImport(CryptoKit)
    convenience init(vault: EvidenceVault) { self.init(vault: vault, sha256: { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }) }
    #endif
    func insert(binding: EvidenceBinding, proof: Data) throws -> EvidenceReference {
        guard !proof.isEmpty, proof.count <= Self.maxProof else { throw EvidenceFault.invalid }
        var bytes = try binding.prefix(); bytes.append(proof)
        guard bytes.count <= Self.maxRecord else { throw EvidenceFault.invalid }
        let ref = try EvidenceReference(handle: UUID().uuidString.lowercased(), digest: sha256(bytes))
        try vault.insert(ref.handle, bytes: bytes)
        guard try vault.read(ref.handle) == bytes else { throw EvidenceFault.corrupt }
        return ref
    }
    func load(_ ref: EvidenceReference, binding: EvidenceBinding) throws -> Data {
        let prefix = try binding.prefix()
        let bytes = try vault.read(ref.handle)
        guard bytes.count <= Self.maxRecord, try sha256(bytes) == ref.digest else { throw EvidenceFault.corrupt }
        guard bytes.starts(with: prefix) else { throw EvidenceFault.mismatch }
        let proof = bytes.dropFirst(prefix.count)
        guard !proof.isEmpty, proof.count <= Self.maxProof else { throw EvidenceFault.corrupt }
        return Data(proof)
    }
    fileprivate func handles(limit: Int) throws -> [String] { try vault.handles(limit: limit) }
    fileprivate func remove(_ handle: String) throws { try vault.remove(handle) }
}

/// Run on the native SQLite executor only. BEGIN IMMEDIATE fences both write/reference
/// and orphan deletion across processes. Only local protected storage I/O inside this
/// transaction; never call storefront, backend, application callbacks or network.
/// All future writers of evidence_ref MUST use this fence.
final class EvidenceLedger {
    private let db: SQLiteStorage, evidence: ProtectedEvidence
    init(db: SQLiteStorage, evidence: ProtectedEvidence) { self.db = db; self.evidence = evidence }
    #if canImport(Security) && canImport(CryptoKit) && os(iOS)
    static func native(db: SQLiteStorage) throws -> EvidenceLedger {
        let ledgerId = try db.scalar("SELECT value FROM sdk_meta WHERE key='ledger_id'")
        return EvidenceLedger(db: db, evidence: ProtectedEvidence(vault: try KeychainEvidenceVault(ledgerId: ledgerId)))
    }
    #endif
    private func validate(_ binding: EvidenceBinding, transactionId: String) throws {
        _ = try binding.prefix()
        let rows = try db.rows("SELECT c.app_id,c.provider,c.environment,c.subject_ref,t.store_identity_digest FROM transactions t JOIN contexts c ON c.id=t.context_id WHERE t.id=? AND t.context_id=?", [transactionId,binding.contextId], limit: 1)
        let expected = [binding.appId,binding.provider,binding.environment,binding.subjectRef,binding.identityDigest]
        guard let row = rows.first, zip(row, expected).allSatisfy({ $0.0.map { Data($0.utf8) } == Data($0.1.utf8) }), row.count == expected.count else { throw EvidenceFault.mismatch }
    }
    /// Only attaches proof to an existing observed transaction. Does NOT verify or grant.
    /// PR11 must revalidate actual signed proof and implement atomic observation ingestion.
    func attach(binding: EvidenceBinding, transactionId: String, proof: Data) throws -> EvidenceReference {
        var result: EvidenceReference?
        try LedgerRepository(db).write { _ in
            try self.validate(binding, transactionId: transactionId)
            let ref = try self.evidence.insert(binding: binding, proof: proof)
            try self.db.execute("UPDATE transactions SET evidence_ref=? WHERE id=? AND context_id=? AND evidence_ref IS NULL", [ref.wire,transactionId,binding.contextId])
            guard try self.db.scalar("SELECT changes()") == "1" else { throw EvidenceFault.referenced }
            result = ref
        }
        guard let result = result else { throw EvidenceFault.unavailable }; return result
    }
    func load(binding: EvidenceBinding, transactionId: String) throws -> Data {
        try validate(binding, transactionId: transactionId)
        guard let ref = try db.rows("SELECT evidence_ref FROM transactions WHERE id=? AND context_id=?", [transactionId,binding.contextId], limit: 1).first?.first ?? nil else { throw EvidenceFault.missing }
        return try evidence.load(EvidenceReference(wire: ref), binding: binding)
    }
    /// Explicit maintenance only. Scan bounded candidates; preserve any handle referenced
    /// by a transaction or immutable observation even if the fingerprint is damaged.
    func collectOrphans(limit: Int = 100) throws -> Int {
        guard (1...100).contains(limit) else { throw EvidenceFault.invalid }
        var removed = 0
        try db.transaction {
            for handle in try self.evidence.handles(limit: limit) {
                guard EvidenceReference.isHandle(handle) else { throw EvidenceFault.corrupt }
                let pattern = "ev1:\(handle):%"
                let count = try self.db.rows("SELECT 1 FROM transactions WHERE evidence_ref LIKE ? UNION ALL SELECT 1 FROM observations WHERE evidence_ref LIKE ? LIMIT 1", [pattern,pattern], limit: 1)
                if count.isEmpty { try self.evidence.remove(handle); removed += 1 }
            }
        }
        return removed
    }
}
