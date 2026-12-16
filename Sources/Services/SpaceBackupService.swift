import Foundation

/// 空间配置加密备份与恢复（可迁移配置 vs 不可迁移 WebKit 会话的明确边界）。
///
/// 说明：
/// - 可导出/恢复：空间名称、图标、颜色、备注、标签、AI 类型、首页、固定指纹、绑定节点名称/国家、锁定模式、微扰开关；
/// - 不可跨设备迁移：WKWebsiteDataStore 中的 Cookie、LocalStorage、IndexedDB 与订阅链接凭证（均绑定本机沙盒与 Keychain）。
enum SpaceBackupService {
    enum BackupError: LocalizedError, Equatable {
        case unsupportedSchemaVersion(Int)
        case invalidSpaceData(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedSchemaVersion(let version):
                return "不支持的备份格式版本（schemaVersion = \(version)）"
            case .invalidSpaceData(let reason):
                return "备份文件包含无效空间数据：\(reason)"
            }
        }
    }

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

    static func exportJSON(spaces: [Space], appVersion: String = AppVersion.current) throws -> Data {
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
        guard bundle.schemaVersion == 1 else {
            throw BackupError.unsupportedSchemaVersion(bundle.schemaVersion)
        }
        return try bundle.spaces.map { item in
            let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw BackupError.invalidSpaceData("空间名称不能为空")
            }
            guard let url = URL(string: item.homepageURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false else {
                throw BackupError.invalidSpaceData("空间「\(trimmedName)」首页链接必须为有效的 HTTPS URL")
            }
            guard TimeZone(identifier: item.fingerprint.timeZoneID) != nil,
                  AIRegionPolicy.isSupportedFingerprint(
                    timeZoneID: item.fingerprint.timeZoneID,
                    locale: item.fingerprint.locale,
                    language: item.fingerprint.language
                  ) else {
                throw BackupError.invalidSpaceData("空间「\(trimmedName)」指纹时区或语言不受支持")
            }
            if let country = item.country, !AIRegionPolicy.isSupported(countryCode: country) {
                throw BackupError.invalidSpaceData("空间「\(trimmedName)」所属地区（\(country)）不受支持")
            }
            var s = Space(
                name: trimmedName,
                colorHex: item.colorHex,
                emoji: item.emoji,
                fingerprint: item.fingerprint,
                proxy: .none,
                avatarImageData: nil,
                ai: item.ai,
                homepageURL: url.absoluteString,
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
