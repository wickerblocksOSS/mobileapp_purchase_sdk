#if canImport(Security) && os(iOS)
import Foundation
import Security

/// SDK-private, installation-bound Keychain records. No access group or iCloud sync.
final class KeychainEvidenceVault: EvidenceVault {
    private let service: String
    init(ledgerId: String) throws {
        guard EvidenceReference.isHandle(ledgerId) else { throw EvidenceFault.invalid }
        service = "dev.storepurchases.protected-evidence.v1." + ledgerId
    }
    private func query(_ handle: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrSynchronizable as String: false]
        if let handle = handle { q[kSecAttrAccount as String] = handle }; return q
    }
    private func fault(_ status: OSStatus) -> EvidenceFault {
        switch status {
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed: return .locked
        case errSecNotAvailable, errSecAuthFailed: return .keyUnavailable
        case errSecDecode: return .corrupt
        default: return .unavailable
        }
    }
    func insert(_ handle: String, bytes: Data) throws {
        guard EvidenceReference.isHandle(handle), bytes.count <= ProtectedEvidence.maxRecord else { throw EvidenceFault.invalid }
        var q = query(handle); q[kSecValueData as String] = bytes
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw fault(status) }
    }
    func read(_ handle: String) throws -> Data {
        guard EvidenceReference.isHandle(handle) else { throw EvidenceFault.invalid }
        var q = query(handle); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?; let status = SecItemCopyMatching(q as CFDictionary, &value)
        guard status == errSecSuccess else { throw fault(status) }
        guard let data = value as? Data, data.count <= ProtectedEvidence.maxRecord else { throw EvidenceFault.corrupt }; return data
    }
    func remove(_ handle: String) throws {
        guard EvidenceReference.isHandle(handle) else { throw EvidenceFault.invalid }
        let status = SecItemDelete(query(handle) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw fault(status) }
    }
    func handles(limit: Int) throws -> [String] {
        var q = query(); q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitAll
        var value: CFTypeRef?; let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }; guard status == errSecSuccess else { throw fault(status) }
        guard let rows = value as? [[String: Any]] else { throw EvidenceFault.corrupt }
        let handles = rows.compactMap { $0[kSecAttrAccount as String] as? String }
        guard handles.count == rows.count, handles.allSatisfy(EvidenceReference.isHandle) else { throw EvidenceFault.corrupt }
        return Array(handles.sorted().prefix(limit))
    }
}
#endif
