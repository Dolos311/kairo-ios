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
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: key
        ]
        return SecItemAdd(add as CFDictionary, nil)
    }
}

/// AES-GCM encrypted persistence for app-owned configuration files.
/// The encryption key is device-only in Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`);
/// failures never fall back to writing new plaintext data, and missing keys never auto-regenerate over
/// existing encrypted files.
enum SecureFileStore {
    private static let magic = Data("MUSESPACES1".utf8)
    private static let keychainService = "com.ema.kairo.secure-files"
    private static let keychainAccount = "configuration-key-v1"
    private static let ioQueue = DispatchQueue(label: "com.ema.kairo.secure-store.io")

    /// 说明 `ThisDeviceOnly` Keychain 密钥与跨设备整机恢复的关系。
    static let keychainPostureNote = "本地配置主密钥仅保存在当前设备的 Keychain（ThisDeviceOnly），不会随 iCloud 或 iTunes 整机备份迁移到新设备；跨设备迁移请使用脱敏配置备份导出/导入。"

    static func protectedConfigDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("Kairo", isDirectory: true)
    }

    static func ensureProtectedDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
                )
            } catch {
                throw StoreError.writeFailed("无法创建受保护目录：\(error.localizedDescription)")
            }
        } else {
            do {
                try fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: dir.path
                )
            } catch {
                throw StoreError.writeFailed("无法设置受保护目录属性：\(error.localizedDescription)")
            }
        }
        var mutableDir = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableDir.setResourceValues(values)
        } catch {
            throw StoreError.writeFailed("无法设置目录备份排除属性：\(error.localizedDescription)")
        }
    }

    static func protectedConfigURL(filename: String) -> URL {
        protectedConfigDirectory().appendingPathComponent(filename, isDirectory: false)
    }

    static func legacyConfigURL(filename: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(filename, isDirectory: false)
    }

    struct RecoveryResult<T> {
        let value: T
        let migratedFromLegacy: Bool
        let recoveredFromLegacy: Bool
    }

    enum StoreError: LocalizedError, Equatable {
        case keychain(OSStatus)
        case keychainUnavailable(OSStatus)
        case keyMissing
        case invalidEnvelope
        case encryptionFailed
        case writeFailed(String)
        case verificationFailed(String)

        var errorDescription: String? {
            switch self {
            case .keychain(let status): return "无法安全读取本地密钥（Keychain：\(status)）"
            case .keychainUnavailable(_): return "设备当前处于锁定状态，请解锁后重试。"
            case .keyMissing: return "本地加密密钥缺失，但检测到已有加密配置。为防止覆盖原有数据，已停止生成新密钥并锁定写入。"
            case .invalidEnvelope: return "本地加密数据格式无效，原文件未被覆盖。"
            case .encryptionFailed: return "本地数据加密失败，原文件未被覆盖。"
            case .writeFailed(let msg): return "本地配置文件写入失败：\(msg)"
            case .verificationFailed(let msg): return "迁移后配置文件校验失败：\(msg)"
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

    /// 将已存在的敏感临时文件或目录标记为不纳入设备备份。
    static func protectTransientFile(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableURL.setResourceValues(values)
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
        let dirs = [
            url.deletingLastPathComponent(),
            protectedConfigDirectory(),
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        ]
        for dir in dirs {
            for name in ["spaces.json", "subscriptions.json"] {
                if isEncryptedUnlocked(dir.appendingPathComponent(name)) {
                    return true
                }
            }
        }
        return false
    }

    /// 原子加密写入：先加密再经系统原子替换写入磁盘（绝不回退明文、绝不破坏旧有效文件）。
    /// 若密钥缺失且磁盘上已有加密配置（当前文件或受保护目录/旧目录 companion 文件），绝不自动生成新密钥。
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
            try ensureProtectedDirectory(parent)
            do {
                try output.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
                var mutableURL = url
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try mutableURL.setResourceValues(values)
            } catch {
                throw StoreError.writeFailed(error.localizedDescription)
            }
        }
    }

    /// 安全的配置加载与迁移/损坏恢复状态机：
    /// 1. 若新主文件存在：必须同时验证加密状态、解密结果与 JSON 解码结果；若主文件仍是明文 JSON，必须先安全加密写入并回读验证全部通过后，才允许删除旧文件；
    /// 2. 若新主文件损坏（非密钥缺失）且旧文件有效：先从旧文件解码，安全加密写入新文件并回读验证加密+解密+解码，全部通过后再清理旧文件；
    /// 3. 密钥缺失、加密失败、回读失败或双文件均损坏时：保留旧文件（及已有加密数据）不动并抛出错误进入锁定状态。
    static func loadWithRecovery<T: Codable>(
        primaryURL: URL,
        legacyURL: URL?,
        readHandler: (URL) throws -> Data?,
        writeHandler: (Data, URL) throws -> Void,
        isEncryptedHandler: (URL) -> Bool = { SecureFileStore.isEncrypted($0) },
        transform: (T) -> T = { $0 }
    ) throws -> RecoveryResult<T>? {
        let fm = FileManager.default
        let primaryExists = fm.fileExists(atPath: primaryURL.path)
        let legacyExists = legacyURL.map { fm.fileExists(atPath: $0.path) } ?? false

        func writeAndVerifyEncrypted(_ value: T) throws -> T {
            let normalized = transform(value)
            let encoded = try JSONEncoder().encode(normalized)
            try writeHandler(encoded, primaryURL)
            guard isEncryptedHandler(primaryURL) else {
                throw StoreError.verificationFailed("新主文件未处于加密状态")
            }
            guard let verifiedData = try readHandler(primaryURL) else {
                throw StoreError.verificationFailed("新主文件回读为空")
            }
            return try JSONDecoder().decode(T.self, from: verifiedData)
        }

        if primaryExists {
            do {
                try ensureProtectedDirectory(primaryURL.deletingLastPathComponent())
                guard let data = try readHandler(primaryURL) else {
                    throw StoreError.invalidEnvelope
                }
                let decoded = try JSONDecoder().decode(T.self, from: data)
                if isEncryptedHandler(primaryURL) {
                    if let legacyURL, legacyExists {
                        try? fm.removeItem(at: legacyURL)
                    }
                    return RecoveryResult(value: decoded, migratedFromLegacy: false, recoveredFromLegacy: false)
                }
                // 主文件是有效明文 JSON：必须先加密并回读验证成功，才能清理旧文件
                let verified = try writeAndVerifyEncrypted(decoded)
                if let legacyURL, legacyExists {
                    try? fm.removeItem(at: legacyURL)
                }
                return RecoveryResult(value: verified, migratedFromLegacy: false, recoveredFromLegacy: false)
            } catch let primaryError {
                if let storeErr = primaryError as? StoreError,
                   case .keyMissing = storeErr {
                    throw storeErr
                }
                if let storeErr = primaryError as? StoreError,
                   case .keychain = storeErr {
                    throw storeErr
                }
                guard let legacyURL, legacyExists else {
                    throw primaryError
                }
                // 新文件损坏且旧文件存在：尝试从旧文件恢复，绝不覆盖旧文件
                let legacyData = try readHandler(legacyURL)
                guard let legacyData else {
                    throw primaryError
                }
                let recovered = try JSONDecoder().decode(T.self, from: legacyData)
                let verified = try writeAndVerifyEncrypted(recovered)
                try? fm.removeItem(at: legacyURL)
                return RecoveryResult(value: verified, migratedFromLegacy: false, recoveredFromLegacy: true)
            }
        }

        guard let legacyURL, legacyExists else {
            return nil
        }

        guard let legacyData = try readHandler(legacyURL) else {
            return nil
        }
        let decoded = try JSONDecoder().decode(T.self, from: legacyData)
        let verified = try writeAndVerifyEncrypted(decoded)
        try? fm.removeItem(at: legacyURL)
        return RecoveryResult(value: verified, migratedFromLegacy: true, recoveredFromLegacy: false)
    }

    private static func encryptionKey(allowCreateIfMissing: Bool, keyProvider: KeychainKeyProviding) throws -> Data {
        let loaded = keyProvider.loadKey(service: keychainService, account: keychainAccount)
        if loaded.status == errSecSuccess, let key = loaded.data, key.count == 32 {
            return key
        }
        if loaded.status == errSecInteractionNotAllowed {
            throw StoreError.keychainUnavailable(loaded.status)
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
