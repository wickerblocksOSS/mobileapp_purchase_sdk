#if os(iOS)
import Foundation
import CryptoKit
import Security
import Darwin
#if SWIFT_PACKAGE
import PurchaseKEM
#endif

enum LedgerEnvelope {
    static let domain = Data("dev.storepurchases/ledger/v1".utf8)

    static func random(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw StorageFault.io }
        return bytes
    }

    static func transform(_ root: Data, input: Data, seal: Bool) throws -> Data {
        guard root.count == 96, seal || input.count >= 1116 else { throw StorageFault.corrupt }
        var seed = Array(root.prefix(64))
        var shared = [UInt8](repeating: 0, count: 32)
        var ikm = Data(root.suffix(32))
        defer {
            seed.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
            shared.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
            ikm.resetBytes(in: 0..<ikm.count)
        }
        var ct = [UInt8](repeating: 0, count: 1088)
        if seal {
            var coins = try random(32)
            defer { coins.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) } }
            guard wb_purchase_enc(seed, coins, &ct, &shared) == 0 else { throw StorageFault.io }
        } else {
            ct = Array(input.prefix(1088))
            guard wb_purchase_dec(seed, ct, &shared) == 0 else { throw StorageFault.corrupt }
        }
        ikm.append(contentsOf: shared)
        let aad = domain + Data(ct)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm),
            salt: Data(repeating: 0, count: 32), info: aad, outputByteCount: 32)
        if seal {
            guard let combined = try AES.GCM.seal(input, using: key, authenticating: aad).combined else { throw StorageFault.io }
            return Data(ct) + combined
        }
        do {
            let box = try AES.GCM.SealedBox(combined: Data(input.dropFirst(1088)))
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch { throw StorageFault.corrupt }
    }
}

final class SealedLedger {
    private let path: URL
    private let lock: Int32
    private let magic = Data("WBPSK001".utf8)
    private var root = Data()

    init(_ path: URL) throws {
        self.path = path
        let fd = Darwin.open(path.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StorageFault.io }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw StorageFault.busy }
        lock = fd
    }

    deinit {
        root.resetBytes(in: 0..<root.count)
        Darwin.close(lock)
    }

    private func deviceKey(create: Bool) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.storepurchases.ledger.v1",
            kSecAttrAccount as String: "ledger",
            kSecAttrSynchronizable as String: false
        ]
        var read = query
        read[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 96 { return data }
        guard create, status == errSecItemNotFound else { throw StorageFault.io }
        let data = Data(try LedgerEnvelope.random(96))
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = data
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw StorageFault.io }
        return data
    }

    func load() throws -> Data? {
        let fm = FileManager.default
        for suffix in ["-wal", "-shm", "-journal"] where fm.fileExists(atPath: path.path + suffix) {
            throw StorageFault.corrupt
        }
        let exists = fm.fileExists(atPath: path.path)
        root = try deviceKey(create: !exists)
        guard exists else { return nil }
        let data = try Data(contentsOf: path)
        guard data.starts(with: magic) else { throw StorageFault.corrupt }
        return try LedgerEnvelope.transform(root, input: Data(data.dropFirst(magic.count)), seal: false)
    }

    func save(_ plain: Data) throws {
        let data = magic + (try LedgerEnvelope.transform(root, input: plain, seal: true))
        let temp = path.path + ".new"
        if unlink(temp) != 0 && errno != ENOENT { throw StorageFault.io }
        let fd = Darwin.open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StorageFault.io }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(temp, path.path) == 0 else { throw StorageFault.io }
        let dir = Darwin.open(path.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
        guard dir >= 0 else { throw StorageFault.io }
        defer { Darwin.close(dir) }
        guard fsync(dir) == 0 else { throw StorageFault.io }
    }
}
#endif
