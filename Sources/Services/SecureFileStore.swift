import Foundation
import CryptoKit
import Security

protocol KeychainKeyProviding {
    func loadKey(service: String, account: String) -> (status: OSStatus, data: Data?)
    func saveKey(_ key: Data, service: String, account: String) -> OSStatus
}

struct SystemKeychainKeyProvider: KeychainKeyProviding {
    func loadKey(service: String, account: String) -> (status: OSStatus, data: Data?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func saveKey(_ key: Data, service: String, account: String) -> OSStatus {
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key
        ]
        return SecItemAdd(add as CFDictionary, nil)
    }
}

/// AES-GCM encrypted persistence for app-owned configuration files.
/// The encryption key is device-only in Keychain; failures never fall back
/// to writing new plaintext data, and missing keys never auto-regenerate over
/// existing encrypted files.
enum SecureFileStore {
    private static let magic = Data("MUSESPACES1".utf8)
    private static let keychainService = "com.ema.kairo.secure-files"
    private static let keychainAccount = "configuration-key-v1"
    private static let ioQueue = DispatchQueue(label: "com.ema.kairo.secure-store.io")

    enum StoreError: LocalizedError, Equatable {
        case keychain(OSStatus)
        case keyMissing
        case invalidEnvelope
        case encryptionFailed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .keychain(let status): return "无法安全读取本地密钥（Keychain：\(status)）"
            case .keyMissing: return "本地加密密钥缺失，但检测到已有加密配置。为防止覆盖原有数据，已停止生成新密钥并锁定写入。"
            case .invalidEnvelope: return "本地加密数据格式无效，原文件未被覆盖。"
            case .encryptionFailed: return "本地数据加密失败，原文件未被覆盖。"
            case .writeFailed(let msg): return "本地配置文件写入失败：\(msg)"
            }
        }
    }

    /// Returns nil when the file does not exist. Legacy JSON is returned as-is
    /// so callers can decode it and migrate it on the next successful save.
    static func read(from url: URL, keyProvider: KeychainKeyProviding = SystemKeychainKeyProvider()) throws -> Data? {
        try ioQueue.sync {
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            let raw = try Data(contentsOf: url)
            guard raw.starts(with: magic) else { return raw }
            let payload = raw.dropFirst(magic.count)
            guard let box = try? AES.GCM.SealedBox(combined: Data(payload)) else {
                throw StoreError.invalidEnvelope
            }
            // 读取加密文件时绝不自动生成新密钥
            let keyData = try encryptionKey(allowCreateIfMissing: false, keyProvider: keyProvider)
            do {
                return try AES.GCM.open(box, using: SymmetricKey(data: keyData))
            } catch {
                throw StoreError.invalidEnvelope
            }
        }
    }

    static func isEncrypted(_ url: URL) -> Bool {
        ioQueue.sync {
            isEncryptedUnlocked(url)
        }
    }

    private static func isEncryptedUnlocked(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: magic.count)) == magic
    }

    private static func hasEncryptedCompanionFiles(near url: URL) -> Bool {
        if isEncryptedUnlocked(url) { return true }
        let dir = url.deletingLastPathComponent()
        for name in ["spaces.json", "subscriptions.json"] {
            if isEncryptedUnlocked(dir.appendingPathComponent(name)) {
                return true
            }
        }
        return false
    }

    /// 原子加密写入：先加密再经系统原子替换写入磁盘（绝不回退明文、绝不破坏旧有效文件）。
    /// 若密钥缺失且磁盘上已有加密配置（当前文件或同目录 spaces.json / subscriptions.json），绝不自动生成新密钥。
    static func write(_ data: Data, to url: URL, keyProvider: KeychainKeyProviding = SystemKeychainKeyProvider()) throws {
        try ioQueue.sync {
            let allowCreate = !hasEncryptedCompanionFiles(near: url)
            let key = SymmetricKey(data: try encryptionKey(allowCreateIfMissing: allowCreate, keyProvider: keyProvider))
            guard let box = try? AES.GCM.seal(data, using: key),
                  let combined = box.combined else {
                throw StoreError.encryptionFailed
            }
            var output = magic
            output.append(combined)
            let parent = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            do {
                try output.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                throw StoreError.writeFailed(error.localizedDescription)
            }
        }
    }

    private static func encryptionKey(allowCreateIfMissing: Bool, keyProvider: KeychainKeyProviding) throws -> Data {
        let loaded = keyProvider.loadKey(service: keychainService, account: keychainAccount)
        if loaded.status == errSecSuccess, let key = loaded.data, key.count == 32 {
            return key
        }
        guard loaded.status == errSecItemNotFound else { throw StoreError.keychain(loaded.status) }
        guard allowCreateIfMissing else { throw StoreError.keyMissing }

        var bytes = [UInt8](repeating: 0, count: 32)
        let randomStatus = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard randomStatus == errSecSuccess else { throw StoreError.keychain(randomStatus) }
        let key = Data(bytes)
        let addStatus = keyProvider.saveKey(key, service: keychainService, account: keychainAccount)
        if addStatus == errSecSuccess { return key }
        if addStatus == errSecDuplicateItem {
            let retry = keyProvider.loadKey(service: keychainService, account: keychainAccount)
            if retry.status == errSecSuccess, let retryKey = retry.data, retryKey.count == 32 {
                return retryKey
            }
            throw StoreError.keychain(retry.status)
        }
        throw StoreError.keychain(addStatus)
    }
}
