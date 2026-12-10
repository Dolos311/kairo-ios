import Foundation

/// AI 厂商地区合规与防关联策略：
/// - 永久硬拦截 CN（中国大陆）节点、IP、时区与简体中文语言，绝不出现 CN；
/// - HK（香港）已按最新厂商支持情况默认放行；
/// - 其他受限地区支持在「安全中心 → 地区合规与动态放行」中按需实时放行，无需等待 App 更新。
enum AIRegionPolicy {
    static let customAllowedStorageKey = "kairo.customAllowedCountries"

    /// 永久硬拦截国家/地区（不可被自定义放行覆盖）。
    static let hardBlockedCountryCodes: Set<String> = ["CN"]

    /// 默认拦截但允许用户按需放行的国家/地区（随 AI 厂商开放政策动态调整）。
    static let defaultRestrictedCountryCodes: Set<String> = [
        "MO", "RU", "BY", "IR", "KP", "SY", "CU"
    ]

    /// 兼容旧引用的受限集合（不含已默认放行的 HK）。
    static var unsupportedCountryCodes: Set<String> {
        hardBlockedCountryCodes.union(defaultRestrictedCountryCodes)
    }

    static let hardBlockedTimeZones: Set<String> = [
        "Asia/Shanghai", "Asia/Chongqing", "Asia/Harbin", "Asia/Urumqi", "Asia/Kashgar"
    ]

    static let optionalRestrictedTimeZones: [String: String] = [
        "Asia/Macau": "MO",
        "Europe/Moscow": "RU",
        "Europe/Minsk": "BY",
        "Asia/Tehran": "IR",
        "Asia/Pyongyang": "KP",
        "Asia/Damascus": "SY",
        "America/Havana": "CU"
    ]

    static let hardBlockedLocalePrefixes: [String] = [
        "zh-cn", "zh-hans"
    ]

    static let optionalRestrictedLocalePrefixes: [(prefix: String, countryCode: String)] = [
        ("zh-mo", "MO"),
        ("ru", "RU"),
        ("be", "BY"),
        ("fa", "IR")
    ]

    static var customAllowedCountries: Set<String> {
        let raw = UserDefaults.standard.stringArray(forKey: customAllowedStorageKey) ?? []
        return Set(raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() })
            .subtracting(hardBlockedCountryCodes)
    }

    static func setCustomAllowed(_ countryCode: String, allowed: Bool) {
        let code = countryCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !code.isEmpty, !hardBlockedCountryCodes.contains(code) else { return }
        var current = customAllowedCountries
        if allowed {
            current.insert(code)
        } else {
            current.remove(code)
        }
        UserDefaults.standard.set(Array(current).sorted(), forKey: customAllowedStorageKey)
    }

    static func isSupported(countryCode: String?) -> Bool {
        guard let code = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !code.isEmpty else { return true }
        if hardBlockedCountryCodes.contains(code) { return false }
        if customAllowedCountries.contains(code) { return true }
        return !defaultRestrictedCountryCodes.contains(code)
    }

    static func blockedReason(for countryCode: String?) -> String? {
        guard let code = countryCode?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !code.isEmpty,
              !isSupported(countryCode: code) else { return nil }
        if hardBlockedCountryCodes.contains(code) {
            return "地区 \(code)（\(displayName(for: code))）属于永久拦截地区，禁止用于 AI 空间"
        }
        return "地区 \(code)（\(displayName(for: code))）默认受限（可在安全中心动态放行）"
    }

    static func isSupportedFingerprint(timeZoneID: String, locale: String, language: String) -> Bool {
        if hardBlockedTimeZones.contains(timeZoneID) { return false }
        if let ownerCountry = optionalRestrictedTimeZones[timeZoneID],
           !customAllowedCountries.contains(ownerCountry) {
            return false
        }
        let loc = locale.lowercased()
        let lang = language.lowercased()
        if hardBlockedLocalePrefixes.contains(where: { loc.hasPrefix($0) || lang.hasPrefix($0) }) {
            return false
        }
        for entry in optionalRestrictedLocalePrefixes {
            if (loc.hasPrefix(entry.prefix) || lang.hasPrefix(entry.prefix)),
               !customAllowedCountries.contains(entry.countryCode) {
                return false
            }
        }
        return true
    }

    static func displayName(for code: String) -> String {
        switch code.uppercased() {
        case "CN": return "中国大陆"
        case "HK": return "中国香港"
        case "MO": return "中国澳门"
        case "RU": return "俄罗斯"
        case "BY": return "白俄罗斯"
        case "IR": return "伊朗"
        case "KP": return "朝鲜"
        case "SY": return "叙利亚"
        case "CU": return "古巴"
        case "US": return "美国"
        case "JP": return "日本"
        case "SG": return "新加坡"
        case "GB": return "英国"
        case "DE": return "德国"
        case "TW": return "中国台湾"
        case "KR": return "韩国"
        case "CA": return "加拿大"
        case "AU": return "澳大利亚"
        case "FR": return "法国"
        case "NL": return "荷兰"
        default: return code.uppercased()
        }
    }

    /// 从节点名称与服务器域名自动推断国家/地区代码。
    /// 优先匹配国旗 Emoji 与明确地区词，避免把受限地区节点当作“未知地区”放行。
    static func inferCountry(from label: String, host: String) -> String? {
        let flagMap: [(String, String)] = [
            ("🇨🇳", "CN"), ("🇭🇰", "HK"), ("🇲🇴", "MO"), ("🇷🇺", "RU"),
            ("🇧🇾", "BY"), ("🇮🇷", "IR"), ("🇰🇵", "KP"), ("🇸🇾", "SY"), ("🇨🇺", "CU"),
            ("🇺🇸", "US"), ("🇯🇵", "JP"), ("🇸🇬", "SG"), ("🇬🇧", "GB"),
            ("🇩🇪", "DE"), ("🇹🇼", "TW"), ("🇰🇷", "KR"), ("🇨🇦", "CA"),
            ("🇦🇺", "AU"), ("🇫🇷", "FR"), ("🇳🇱", "NL")
        ]
        for (flag, code) in flagMap where label.contains(flag) {
            return code
        }

        let lower = label.lowercased()
        let keywordMap: [(keywords: [String], code: String)] = [
            (["中国", "大陆", "回国", "直连", "北京", "上海", "广州", "深圳", "杭州", "china", "mainland", "zh-cn", "zhcn", "zh_cn", "chn", "中国节点", "内地"], "CN"),
            (["香港", "hong kong", "hongkong", "繁中", "zh-hk", "zhhk", "hkg"], "HK"),
            (["澳门", "macau", "macao", "zh-mo", "zhmo", "moc"], "MO"),
            (["俄罗斯", "莫斯科", "russia", "moscow"], "RU"),
            (["白俄罗斯", "belarus"], "BY"),
            (["伊朗", "iran"], "IR"),
            (["朝鲜", "north korea"], "KP"),
            (["叙利亚", "syria"], "SY"),
            (["古巴", "cuba"], "CU"),
            (["美国", "洛杉矶", "圣何塞", "纽约", "西雅图", "芝加哥", "达拉斯", "united states", "america"], "US"),
            (["日本", "东京", "大阪", "japan", "tokyo", "osaka"], "JP"),
            (["新加坡", "狮城", "singapore"], "SG"),
            (["英国", "伦敦", "united kingdom", "britain", "london"], "GB"),
            (["德国", "法兰克福", "germany", "frankfurt", "berlin"], "DE"),
            (["台湾", "台北", "taiwan", "taipei"], "TW"),
            (["韩国", "首尔", "korea", "seoul"], "KR"),
            (["加拿大", "多伦多", "温哥华", "canada"], "CA"),
            (["澳大利亚", "澳洲", "悉尼", "australia", "sydney"], "AU"),
            (["法国", "巴黎", "france", "paris"], "FR"),
            (["荷兰", "阿姆斯特丹", "netherlands", "amsterdam"], "NL")
        ]
        for entry in keywordMap {
            if entry.keywords.contains(where: { lower.contains($0) }) {
                return entry.code
            }
        }

        let tokens = lower
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let codeTokens: [(String, String)] = [
            ("cn", "CN"), ("chn", "CN"), ("zhcn", "CN"), ("hk", "HK"), ("hkg", "HK"),
            ("mo", "MO"), ("moc", "MO"), ("ru", "RU"), ("rus", "RU"), ("by", "BY"),
            ("ir", "IR"), ("kp", "KP"), ("sy", "SY"), ("cu", "CU"),
            ("us", "US"), ("usa", "US"), ("jp", "JP"), ("jpn", "JP"),
            ("sg", "SG"), ("sgp", "SG"), ("gb", "GB"), ("uk", "GB"),
            ("de", "DE"), ("deu", "DE"), ("tw", "TW"), ("twn", "TW"),
            ("kr", "KR"), ("kor", "KR"), ("ca", "CA"), ("can", "CA"),
            ("au", "AU"), ("aus", "AU"), ("fr", "FR"), ("nl", "NL")
        ]
        for token in tokens {
            if let match = codeTokens.first(where: { $0.0 == token }) {
                return match.1
            }
        }

        let lowerHost = host.lowercased()
        if lowerHost.hasSuffix(".cn") { return "CN" }
        if lowerHost.hasSuffix(".hk") { return "HK" }
        if lowerHost.hasSuffix(".mo") { return "MO" }
        if lowerHost.hasSuffix(".ru") { return "RU" }
        if lowerHost.hasSuffix(".ir") { return "IR" }
        if lowerHost.hasSuffix(".by") { return "BY" }
        return nil
    }
}
