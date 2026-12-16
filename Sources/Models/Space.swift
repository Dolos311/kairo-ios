import Foundation

enum AppVersion {
    static var current: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.8.2"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "82"
    }
}

/// 一个空间只属于一个 AI：Muse、ChatGPT、Claude、Grok，
/// 或者用户自己填的网址。不只是 Muse——以后就是浏览器，
/// 哪个 AI 都是一个网页，登录官网就能聊。
/// 这是 Ling 定死的规矩：一个空间只能登录一个账号、一个 AI，
/// 绝不允许一个空间里既登 Muse 又登 ChatGPT。
/// 网址是用户自己换的（“直接让用户自己可以更换网址”）——
/// 换 AI 就是换这个空间的身份，旧 AI 的登录数据要清掉
/// （见 SpaceStore.changeAI），不然一个空间里会攒下两个 AI 的登录。
enum AIProvider: String, CaseIterable, Codable {
    case muse, chatgpt, claude, grok, custom

    var label: String {
        switch self {
        case .muse: return "Muse"
        case .chatgpt: return "ChatGPT"
        case .claude: return "Claude"
        case .grok: return "Grok"
        case .custom: return "自定义"
        }
    }

    /// 这个 AI 默认打开的首页。
    var homepageURL: String {
        switch self {
        case .muse: return "https://muse.ai/"
        case .chatgpt: return "https://chatgpt.com/"
        case .claude: return "https://claude.ai/"
        case .grok: return "https://grok.com/"
        case .custom: return ""
        }
    }

    /// 这个 AI 登录 / 聊天用的域名（导航守卫用）。
    /// 别的 AI 的这些域名，在这个空间里打不开。
    var chatHosts: [String] {
        switch self {
        case .muse: return ["muse.ai"]
        case .chatgpt: return ["chatgpt.com", "chat.openai.com"]
        case .claude: return ["claude.ai"]
        case .grok: return ["grok.com"]
        case .custom: return []
        }
    }

    /// 登录时跳过去的认证域名（同样守卫）。
    var authHosts: [String] {
        switch self {
        case .muse: return []
        case .chatgpt: return ["auth.openai.com", "platform.openai.com"]
        case .claude: return ["console.anthropic.com"]
        case .grok: return []
        case .custom: return []
        }
    }

    /// 这个空间允许打开的 AI 域名（自己的聊天 + 认证域名）。
    var allowedHosts: [String] { chatHosts + authHosts }

    /// 导入 Cookie 时允许的域名白名单，防止无关站点数据混入空间。
    var allowedCookieDomains: [String] {
        switch self {
        case .muse: return ["muse.ai", "meta.ai", "meta.com", "facebook.com", "metaaivm.com"]
        case .chatgpt: return ["chatgpt.com", "openai.com", "auth.openai.com", "platform.openai.com"]
        case .claude: return ["claude.ai", "anthropic.com", "console.anthropic.com"]
        case .grok: return ["grok.com", "x.ai", "x.com"]
        case .custom: return []
        }
    }

    func cookieDomainAllowed(_ rawDomain: String, customHost: String?) -> Bool {
        let domain = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        guard !domain.isEmpty else { return false }
        let targets: [String]
        if self == .custom {
            guard let customHost, !customHost.isEmpty else { return false }
            targets = [customHost.lowercased()]
        } else {
            targets = allowedCookieDomains
        }
        return targets.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }

    /// 所有 AI 的域名合集（导航守卫的黑名单底本）。
    static var allAIHosts: [(host: String, provider: AIProvider)] {
        AIProvider.allCases.flatMap { p in
            (p.chatHosts + p.authHosts).map { (host: $0, provider: p) }
        }
    }

    /// 这个网址是不是别的 AI 的登录页？是的话返回那个 AI，
    /// 导航守卫用它来拦。自己的 AI、不是 AI 的站，都返回 nil。
    /// x.com 不在黑名单里：它是社交站，不是 AI 聊天页，
    /// Grok 登录要走 x.com 时，Grok 空间里放行，别的空间也不拦。
    static func otherAI(for url: URL, current: AIProvider, customHost: String?) -> AIProvider? {
        guard let host = url.host?.lowercased() else { return nil }
        // 自定义空间自己的域名放行。
        if current == .custom, let customHost, !customHost.isEmpty,
           host == customHost || host.hasSuffix("." + customHost) { return nil }
        for (aiHost, provider) in allAIHosts where provider != current {
            if host == aiHost || host.hasSuffix("." + aiHost) { return provider }
        }
        return nil
    }
}

/// A Space is one person, one Muse account, one complete browser.
/// Everything that can leak identity is owned by the Space, never shared.
struct Space: Identifiable, Codable, Equatable {
    var id: UUID
    /// WKWebsiteDataStore identifier. One UUID = one persistent store.
    /// iOS 17+: `WKWebsiteDataStore(forIdentifier: id)`
    var dataStoreID: UUID
    var name: String          // e.g. "Dad"
    var colorHex: String      // e.g. "#5B8DEF"
    var emoji: String         // Space avatar fallback, e.g. "👨"
    /// 用户自己导入的头像（256×256 JPEG），有它就用它，没它用 emoji。
    var avatarImageData: Data? = nil
    var note: String
    var tags: [String]? = nil
    var createdAt: Date
    var lastUsedAt: Date?
    var lastURL: String       // restore point, default = homepageURL
    /// 这个空间属于哪个 AI（默认 Muse）。一个空间一个 AI，绝不混登。
    var ai: AIProvider = .muse
    /// 这个空间的首页：AI 的官网，用户自己能换。
    var homepageURL: String = "https://muse.ai/"
    var fingerprint: FingerprintProfile
    var proxy: ProxyConfig
    /// 代理开关，默认关闭：新建空间时没选节点就是关的，
    /// 打开后这个空间才能联网；关了就离线，不会直连。
    var proxyEnabled: Bool = false
    /// Legacy compatibility field from the old setup-confirmation UI.
    /// Account identity is not inferred from cookie presence; all new Spaces set this to true.
    var setupConfirmed: Bool = true
    /// 锚定的出口 IP（用于检测机场节点后台悄悄换 IP 导致的跨区/跳变风险）。
    var pinnedExitIP: String? = nil
    var pinnedExitCountry: String? = nil
    /// v0.7.3：最后一次成功应用的代理节点快照，确保订阅刷新或无参切换失败时也能精确回滚到旧节点。
    var lastAppliedNode: ProxyNode? = nil
    /// 是否启用 WebKit 锁定模式（关闭 JIT 与高危 Web 特性，极致防漏洞）。
    var lockdownMode: Bool = false
    /// 是否启用 Canvas/Audio 1-bit 微扰（默认关闭以兼容 Cloudflare Turnstile；同机多空间隔离靠独立数据仓库与独立 IP）。
    var canvasFarbling: Bool = false
    /// 自动识别的当前空间已登录账号（邮箱或用户名，仅本地展示）。
    var accountEmail: String? = nil
    /// 空间专属网页缩放百分比（80–125，默认 100）。
    var webZoomPercent: Int? = nil

    /// 自定义空间的域名（homepageURL 的 host），导航守卫用。
    var customHost: String? {
        guard ai == .custom else { return nil }
        return URL(string: homepageURL)?.host?.lowercased()
    }

    /// 空间专属防检测扰动种子（由空间 UUID 确定性派生，每次加载保持一致，不随重启变化）。
    var identitySeed: UInt32 {
        var hash: UInt32 = 2166136261
        for b in id.uuidString.utf8 {
            hash ^= UInt32(b)
            hash = hash &* 16777619
        }
        return hash == 0 ? 0x9e3779b9 : hash
    }

    init(name: String, colorHex: String = "#5B8DEF", emoji: String = "👤") {
        self.init(name: name, colorHex: colorHex, emoji: emoji,
                  fingerprint: FingerprintProfile.defaultEnglish(), proxy: .none)
    }

    /// 完整创建：空间数据仓库和网络配置在创建时确定。
    init(name: String, colorHex: String = "#5B8DEF", emoji: String, fingerprint: FingerprintProfile, proxy: ProxyConfig, avatarImageData: Data? = nil, ai: AIProvider = .muse, homepageURL: String? = nil, setupConfirmed: Bool = true, lockdownMode: Bool = false, canvasFarbling: Bool = false) {
        let id = UUID()
        self.id = id
        self.dataStoreID = id
        self.name = name
        self.colorHex = colorHex
        self.emoji = emoji
        self.avatarImageData = avatarImageData
        self.note = ""
        self.createdAt = Date()
        self.lastUsedAt = nil
        self.ai = ai
        let home = (homepageURL?.isEmpty == false ? homepageURL! : ai.homepageURL)
        self.homepageURL = home
        self.lastURL = home
        self.fingerprint = fingerprint
        self.proxy = proxy
        // 建空间时选了节点，代理就是开的；没选就是关的。
        self.proxyEnabled = proxy.kind != .none
        self.setupConfirmed = setupConfirmed
        self.lockdownMode = lockdownMode
        self.canvasFarbling = canvasFarbling
    }
}

/// Pinned, coherent fingerprint. Generated once, never randomised per launch.
/// A fingerprint whose parts disagree (US IP + Shanghai timezone + zh-CN)
/// is more suspicious than a plain real one.
enum UserAgentKind: String, Codable, Equatable, CaseIterable {
    /// 标准化 WKWebView 兼容 UA（不含 Version/ 与 Safari/604.1，与底层 WKWebView 引擎一致）
    case wkWebView
    /// 独立维护的 Safari 兼容 UA 模板（含独立版本声明与 Safari/604.1，仅作兼容性备选）
    case safari
}

/// 集中管理的本地 UA 模板策略（单一事实来源）：
/// - 目标是提供稳定、可控、兼容性良好的浏览器环境，而非采集或冒充真实设备；
/// - 绝不通过 ProcessInfo 系统版本推导 Safari Version/X.Y；
/// - 调整 UA 仅影响浏览器兼容性识别，不改变真实 IP 地理位置或服务端地区授权。
enum UserAgentTemplatePolicy {
    static let defaultKind: UserAgentKind = .wkWebView

    /// 标准化 WKWebView 兼容模板（Mobile/15E148 为 WebKit 历史冻结兼容标记，不代表真机 Build）
    static let standardizedWKWebViewTemplate =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"

    /// 独立维护的 Safari 兼容模板（Version/18.6 为独立模板常量，绝不从 iOS 18_7 推导）
    static let standardizedSafariTemplate =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1"

    static func userAgent(for kind: UserAgentKind) -> String {
        switch kind {
        case .wkWebView:
            return standardizedWKWebViewTemplate
        case .safari:
            return standardizedSafariTemplate
        }
    }
}

struct FingerprintProfile: Codable, Equatable {
    var locale: String        // "en-US"
    var language: String      // "en-US"
    var timeZoneID: String    // "America/New_York"
    var userAgent: String     // full UA, must match platform + WebGL vendor
    var platform: String      // "iPhone"
    var screenWidth: Int
    var screenHeight: Int
    var devicePixelRatio: Double
    var webGLVendor: String
    var webGLRenderer: String
    var hardwareConcurrency: Int
    var deviceMemoryGB: Int
    var webRTCBlocked: Bool   // true: never leak a local IP
    var maxTouchPoints: Int = 5   // iPhone 一律 5 点触控
    var colorDepth: Int = 24      // iPhone 屏幕色深（24 / 30 bit）
    var deviceLabel: String? = nil
    var userAgentKind: UserAgentKind = UserAgentTemplatePolicy.defaultKind

    static let defaultUserAgentKind: UserAgentKind = UserAgentTemplatePolicy.defaultKind

    init(
        locale: String,
        language: String,
        timeZoneID: String,
        userAgent: String,
        platform: String,
        screenWidth: Int,
        screenHeight: Int,
        devicePixelRatio: Double,
        webGLVendor: String,
        webGLRenderer: String,
        hardwareConcurrency: Int,
        deviceMemoryGB: Int,
        webRTCBlocked: Bool,
        maxTouchPoints: Int = 5,
        colorDepth: Int = 24,
        deviceLabel: String? = nil,
        userAgentKind: UserAgentKind = UserAgentTemplatePolicy.defaultKind
    ) {
        self.locale = locale
        self.language = language
        self.timeZoneID = timeZoneID
        self.userAgent = userAgent
        self.platform = platform
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.devicePixelRatio = devicePixelRatio
        self.webGLVendor = webGLVendor
        self.webGLRenderer = webGLRenderer
        self.hardwareConcurrency = hardwareConcurrency
        self.deviceMemoryGB = deviceMemoryGB
        self.webRTCBlocked = webRTCBlocked
        self.maxTouchPoints = maxTouchPoints
        self.colorDepth = colorDepth
        self.deviceLabel = deviceLabel
        self.userAgentKind = userAgentKind
    }

    enum CodingKeys: String, CodingKey {
        case locale, language, timeZoneID, userAgent, platform
        case screenWidth, screenHeight, devicePixelRatio
        case webGLVendor, webGLRenderer, hardwareConcurrency, deviceMemoryGB
        case webRTCBlocked, maxTouchPoints, colorDepth, deviceLabel, userAgentKind
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        locale = try c.decode(String.self, forKey: .locale)
        language = try c.decode(String.self, forKey: .language)
        timeZoneID = try c.decode(String.self, forKey: .timeZoneID)
        userAgent = try c.decode(String.self, forKey: .userAgent)
        platform = try c.decode(String.self, forKey: .platform)
        screenWidth = try c.decode(Int.self, forKey: .screenWidth)
        screenHeight = try c.decode(Int.self, forKey: .screenHeight)
        devicePixelRatio = try c.decode(Double.self, forKey: .devicePixelRatio)
        webGLVendor = try c.decode(String.self, forKey: .webGLVendor)
        webGLRenderer = try c.decode(String.self, forKey: .webGLRenderer)
        hardwareConcurrency = try c.decode(Int.self, forKey: .hardwareConcurrency)
        deviceMemoryGB = try c.decode(Int.self, forKey: .deviceMemoryGB)
        webRTCBlocked = try c.decode(Bool.self, forKey: .webRTCBlocked)
        maxTouchPoints = try c.decodeIfPresent(Int.self, forKey: .maxTouchPoints) ?? 5
        colorDepth = try c.decodeIfPresent(Int.self, forKey: .colorDepth) ?? 24
        deviceLabel = try c.decodeIfPresent(String.self, forKey: .deviceLabel)
        if let explicitKind = try c.decodeIfPresent(UserAgentKind.self, forKey: .userAgentKind) {
            userAgentKind = explicitKind
        } else {
            userAgentKind = Self.inferUserAgentKind(from: userAgent)
        }
    }

    static func inferUserAgentKind(from ua: String) -> UserAgentKind {
        if ua.contains("Version/") && ua.contains("Safari/") {
            return .safari
        }
        return .wkWebView
    }

    static func buildUserAgent(kind: UserAgentKind = UserAgentTemplatePolicy.defaultKind) -> String {
        UserAgentTemplatePolicy.userAgent(for: kind)
    }

    static func defaultEnglish(
        userAgentKind: UserAgentKind = UserAgentTemplatePolicy.defaultKind,
        locale: String = "en-US",
        language: String = "en-US",
        timeZoneID: String = "America/New_York"
    ) -> FingerprintProfile {
        let safeLocale = AIRegionPolicy.isSupportedFingerprint(timeZoneID: timeZoneID, locale: locale, language: language) ? locale : "en-US"
        let safeLanguage = AIRegionPolicy.isSupportedFingerprint(timeZoneID: timeZoneID, locale: locale, language: language) ? language : "en-US"
        let safeTZ = AIRegionPolicy.isSupportedFingerprint(timeZoneID: timeZoneID, locale: safeLocale, language: safeLanguage) ? timeZoneID : "America/New_York"
        return FingerprintProfile(
            locale: safeLocale,
            language: safeLanguage,
            timeZoneID: safeTZ,
            userAgent: buildUserAgent(kind: userAgentKind),
            platform: "iPhone",
            screenWidth: 393,
            screenHeight: 852,
            devicePixelRatio: 3.0,
            webGLVendor: "Apple Inc.",
            webGLRenderer: "Apple GPU",
            hardwareConcurrency: 6,
            deviceMemoryGB: 8,
            webRTCBlocked: true,
            userAgentKind: userAgentKind
        )
    }

    /// Coherence & AI region check: IP country / timezone / language must agree,
    /// and neither the proxy country nor the fingerprint may belong to an AI-unsupported region (e.g. CN/HK/MO/RU).
    func isCoherent(with proxyCountry: String?) -> Bool {
        guard AIRegionPolicy.isSupportedFingerprint(
            timeZoneID: timeZoneID, locale: locale, language: language
        ) else { return false }
        guard let proxyCountry, !proxyCountry.isEmpty else { return true }
        let code = proxyCountry.uppercased()
        guard AIRegionPolicy.isSupported(countryCode: code) else { return false }
        switch code {
        case "US": return timeZoneID.hasPrefix("America/")
        case "CA": return timeZoneID.hasPrefix("America/")
        case "JP": return timeZoneID == "Asia/Tokyo"
        case "SG": return timeZoneID == "Asia/Singapore"
        case "TW": return timeZoneID == "Asia/Taipei"
        case "KR": return timeZoneID == "Asia/Seoul"
        case "GB": return timeZoneID == "Europe/London"
        case "DE": return timeZoneID == "Europe/Berlin"
        case "FR": return timeZoneID == "Europe/Paris"
        case "NL": return timeZoneID == "Europe/Amsterdam"
        case "AU": return timeZoneID.hasPrefix("Australia/")
        default: return true
        }
    }

    /// 本地生成稳定且兼容性优先的浏览器环境配置：
    /// 地区、语言、时区与 UA 模板解耦；绝不采集真实设备信息，也不从系统版本推导 Safari 版本。
    static func random(
        region: ProxyRegion,
        screenSize: (width: Int, height: Int)? = nil,
        userAgentKind: UserAgentKind = UserAgentTemplatePolicy.defaultKind,
        locale: String = "en-US",
        language: String = "en-US"
    ) -> FingerprintProfile {
        struct Archetype {
            let device: String
            let width: Int
            let height: Int
            let cores: Int
            let memoryGB: Int
            let colorDepth: Int
        }
        let archetypes = [
            Archetype(device: "iPhone 15", width: 393, height: 852, cores: 6, memoryGB: 6, colorDepth: 24),
            Archetype(device: "iPhone 15 Pro", width: 393, height: 852, cores: 6, memoryGB: 8, colorDepth: 30),
            Archetype(device: "iPhone 16", width: 393, height: 852, cores: 4, memoryGB: 8, colorDepth: 24),
            Archetype(device: "iPhone 16", width: 393, height: 852, cores: 6, memoryGB: 8, colorDepth: 30),
            Archetype(device: "iPhone 15 Pro Max", width: 430, height: 932, cores: 6, memoryGB: 8, colorDepth: 24),
            Archetype(device: "iPhone 16 Plus", width: 430, height: 932, cores: 4, memoryGB: 8, colorDepth: 30),
            Archetype(device: "iPhone 16 Pro", width: 402, height: 874, cores: 6, memoryGB: 8, colorDepth: 24),
            Archetype(device: "iPhone 16 Pro", width: 402, height: 874, cores: 4, memoryGB: 8, colorDepth: 30),
            Archetype(device: "iPhone 17", width: 402, height: 874, cores: 6, memoryGB: 12, colorDepth: 24),
            Archetype(device: "iPhone 17 Pro", width: 402, height: 874, cores: 6, memoryGB: 12, colorDepth: 30),
            Archetype(device: "iPhone 16 Pro Max", width: 440, height: 956, cores: 6, memoryGB: 8, colorDepth: 24),
            Archetype(device: "iPhone 17 Pro Max", width: 440, height: 956, cores: 6, memoryGB: 12, colorDepth: 30),
            Archetype(device: "iPhone 17 Pro Max", width: 440, height: 956, cores: 4, memoryGB: 12, colorDepth: 24),
            Archetype(device: "iPhone 16e", width: 390, height: 844, cores: 4, memoryGB: 8, colorDepth: 24),
            Archetype(device: "iPhone 16e", width: 390, height: 844, cores: 6, memoryGB: 8, colorDepth: 24),
        ]
        let pool: [Archetype]
        if let screenSize {
            let matching = archetypes.filter { $0.width == screenSize.width && $0.height == screenSize.height }
            pool = matching.isEmpty ? archetypes : matching
        } else {
            pool = archetypes
        }
        let arch = pool.randomElement()!
        let safeLocale = AIRegionPolicy.isSupportedFingerprint(timeZoneID: region.timeZoneID, locale: locale, language: language) ? locale : "en-US"
        let safeLanguage = AIRegionPolicy.isSupportedFingerprint(timeZoneID: region.timeZoneID, locale: locale, language: language) ? language : "en-US"
        return FingerprintProfile(
            locale: safeLocale,
            language: safeLanguage,
            timeZoneID: region.timeZoneID,
            userAgent: buildUserAgent(kind: userAgentKind),
            platform: "iPhone",
            screenWidth: arch.width,
            screenHeight: arch.height,
            devicePixelRatio: 3.0,
            webGLVendor: "Apple Inc.",
            webGLRenderer: "Apple GPU",
            hardwareConcurrency: arch.cores,
            deviceMemoryGB: arch.memoryGB,
            webRTCBlocked: true,
            maxTouchPoints: 5,
            colorDepth: arch.colorDepth,
            deviceLabel: arch.device,
            userAgentKind: userAgentKind
        )
    }

    /// 随机指纹用的机型名（只给界面显示，不参与指纹计算）。
    /// 创建时把机型名也记下来，用户在空间详情里能看到。
    var iosVersionLabel: String {
        if let range = userAgent.range(of: #"CPU iPhone OS ([0-9_]+)"#, options: .regularExpression) {
            let token = String(userAgent[range]).replacingOccurrences(of: "CPU iPhone OS ", with: "")
            return "iOS " + token.replacingOccurrences(of: "_", with: ".")
        }
        return "iOS"
    }

    var deviceName: String {
        if let deviceLabel, !deviceLabel.isEmpty { return deviceLabel }
        switch (screenWidth, screenHeight, deviceMemoryGB) {
        case (440, 956, 12): return "iPhone 17 Pro Max"
        case (440, 956, _): return "iPhone 16 Pro Max"
        case (430, 932, _): return "iPhone 15 Pro Max"
        case (402, 874, 12): return "iPhone 17"
        case (402, 874, _): return "iPhone 16 Pro"
        case (390, 844, _): return "iPhone 16e"
        case (393, 852, 8): return "iPhone 16"
        case (393, 852, 6): return "iPhone 15"
        default: return "iPhone"
        }
    }
}

/// 代理国家 / 地区：创建空间时选，决定随机指纹的时区。
/// 浏览器语言始终是 en-US（最安全、最一致），时区按这里选的地区生成。
enum ProxyRegion: String, CaseIterable, Codable {
    case us = "US"
    case jp = "JP"
    case sg = "SG"
    case gb = "GB"
    case de = "DE"
    case hk = "HK"
    case tw = "TW"
    case kr = "KR"
    case ca = "CA"
    case au = "AU"
    case fr = "FR"
    case nl = "NL"

    /// 常见精选地区（用于新建空间快速选择），全部为 AI 厂商支持地区。
    static var primaryCases: [ProxyRegion] { [.us, .jp, .sg, .gb, .de] }

    var label: String {
        switch self {
        case .us: return "美国"
        case .jp: return "日本"
        case .sg: return "新加坡"
        case .gb: return "英国"
        case .de: return "德国"
        case .hk: return "香港"
        case .tw: return "台湾"
        case .kr: return "韩国"
        case .ca: return "加拿大"
        case .au: return "澳大利亚"
        case .fr: return "法国"
        case .nl: return "荷兰"
        }
    }

    var timeZoneID: String {
        switch self {
        case .us: return "America/New_York"
        case .jp: return "Asia/Tokyo"
        case .sg: return "Asia/Singapore"
        case .gb: return "Europe/London"
        case .de: return "Europe/Berlin"
        case .hk: return "Asia/Hong_Kong"
        case .tw: return "Asia/Taipei"
        case .kr: return "Asia/Seoul"
        case .ca: return "America/Toronto"
        case .au: return "Australia/Sydney"
        case .fr: return "Europe/Paris"
        case .nl: return "Europe/Amsterdam"
        }
    }

    static func from(countryCode: String?) -> ProxyRegion? {
        guard let code = countryCode?.uppercased() else { return nil }
        return ProxyRegion(rawValue: code)
    }
}

/// Per-Space network. `.none` means OFFLINE — never direct.
/// A Space only goes online through its own proxy, set on its own
/// WKWebsiteDataStore (`proxyConfigurations`, iOS 17+). No system TUN,
/// no Packet Tunnel entitlement needed for browser traffic.
///
/// - `.http` / `.socks5`: the Space's data store points straight at the
///   node from the subscription. Lightest path, no local core.
/// - `.local`: the data store points at a per-Space local listener
///   (127.0.0.1:18001, 18002, …) served by the in-process core (v0.3:
///   Libclash / libbox) for VMess / VLESS / Trojan / SS nodes.
/// - `.none`: offline. The WebView is never created direct.
struct ProxyConfig: Codable, Equatable {
    var kind: Kind
    var host: String?
    var port: Int?
    var username: String?
    var password: String?
    var localPort: Int?
    var nodeLabel: String?
    var country: String?
    var subscriptionID: String?
    /// 两跳链式代理的前置低延迟中转节点（sing-box outbound detour）。
    var transitNodeLabel: String? = nil
    var transitSubscriptionID: String? = nil
    /// 是否允许 IPv6（默认关闭，使用 ipv4_only 避免双栈节点 IPv6 泄漏）。
    var enableIPv6: Bool? = nil
    /// 动态家宽粘性会话种子（替换代理用户名/密码中的 {session} 与 {rand} 占位符）。
    var sessionSeed: String? = nil

    enum Kind: String, Codable { case none, http, socks5, local }

    static let none = ProxyConfig(kind: .none, host: nil, port: nil, username: nil, password: nil, localPort: nil, nodeLabel: nil, country: nil, subscriptionID: nil)

    static func generateSessionSeed() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    static func resolvedPlaceholder(_ value: String?, seed: String?) -> String? {
        guard let value, !value.isEmpty else { return value }
        guard value.contains("{session}") || value.contains("{rand}") else { return value }
        let token = (seed?.isEmpty == false) ? seed! : generateSessionSeed()
        return value
            .replacingOccurrences(of: "{session}", with: token)
            .replacingOccurrences(of: "{rand}", with: token)
    }

    func resolvedForRuntime() -> ProxyConfig {
        var copy = self
        copy.username = Self.resolvedPlaceholder(username, seed: sessionSeed)
        copy.password = Self.resolvedPlaceholder(password, seed: sessionSeed)
        return copy
    }
}
