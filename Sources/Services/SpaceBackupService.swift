import Foundation

/// 空间配置加密备份与恢复（可迁移配置 vs 不可迁移 WebKit 会话的明确边界）。
///
/// 说明：
/// - 可导出/恢复：空间名称、图标、颜色、备注、标签、AI 类型、首页、固定指纹、绑定节点名称/国家、锁定模式、微扰开关；
/// - 不可跨设备迁移：WKWebsiteDataStore 中的 Cookie、LocalStorage、IndexedDB 与订阅链接凭证（均绑定本机沙盒与 Keychain）。
enum SpaceBackupService {
    struct BackupBundle: Codable {
        var schemaVersion: Int = 1
        var exportedAt: Date
        var appVersion: String
        var note: String = "仅含空间配置与固定指纹，不含网页 Cookie、登录态或订阅密钥。"
        var spaces: [ExportedSpace]
    }

    struct ExportedSpace: Codable {
        var name: String
        var colorHex: String
        var emoji: String
        var note: String
        var tags: [String]?
        var ai: AIProvider
        var homepageURL: String
        var fingerprint: FingerprintProfile
        var nodeLabel: String?
        var country: String?
        var lockdownMode: Bool
        var canvasFarbling: Bool
    }

    static func exportJSON(spaces: [Space], appVersion: String = "0.7.1") throws -> Data {
        let exported = spaces.map { s in
            ExportedSpace(
                name: s.name,
                colorHex: s.colorHex,
                emoji: s.emoji,
                note: s.note,
                tags: s.tags,
                ai: s.ai,
                homepageURL: s.homepageURL,
                fingerprint: s.fingerprint,
                nodeLabel: s.proxy.nodeLabel,
                country: s.proxy.country,
                lockdownMode: s.lockdownMode,
                canvasFarbling: s.canvasFarbling
            )
        }
        let bundle = BackupBundle(exportedAt: Date(), appVersion: appVersion, spaces: exported)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(bundle)
    }

    static func decodeSpaces(from data: Data) throws -> [Space] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bundle = try decoder.decode(BackupBundle.self, from: data)
        return bundle.spaces.map { item in
            var s = Space(
                name: item.name,
                colorHex: item.colorHex,
                emoji: item.emoji,
                fingerprint: item.fingerprint,
                proxy: .none,
                avatarImageData: nil,
                ai: item.ai,
                homepageURL: item.homepageURL,
                setupConfirmed: true,
                lockdownMode: item.lockdownMode,
                canvasFarbling: item.canvasFarbling
            )
            s.note = item.note
            s.tags = item.tags
            return s
        }
    }
}
