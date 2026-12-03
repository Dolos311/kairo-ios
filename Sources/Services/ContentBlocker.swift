import Foundation
import WebKit

/// 可选、可白名单与可回滚的 WKContentRuleList 内容拦截器。
///
/// 安全默认策略：
/// - 默认关闭（`enabled = false`），绝不影响 Meta / OpenAI / Claude / Grok / Cloudflare / OAuth 登录与聊天；
/// - 启用时内置轻量追踪器规则（排除一切 AI、登录、认证与 CDN 基础域）；
/// - 任何包含受保护域名的规则在编译前会被自动过滤，确保 `hasAuthConflict()` 恒为 false；
/// - 支持按站点临时放行（allowlist）、规则统计与编译失败自动回滚到上一份可用规则。
@MainActor
enum ContentBlocker {
    private static let enabledKey = "kairo.contentBlocker.enabled"
    private static let allowlistKey = "kairo.contentBlocker.allowlist"
    private static let ruleListIdentifier = "com.ema.kairo.tracking-blocker.v3"

    private(set) static var cachedRuleList: WKContentRuleList?
    private(set) static var activeRuleCount: Int = 0
    private(set) static var lastError: String?
    private(set) static var lastCompiledAt: Date?

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var allowlistedHosts: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: allowlistKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: allowlistKey) }
    }

    /// 绝不允许拦截的核心 AI、认证与反爬域名。
    static var protectedDomains: [String] {
        var hosts = Set(AIProvider.allCases.flatMap(\.allowedHosts))
        hosts.formUnion(SingBoxConfig.metaAuthSuffixes)
        hosts.formUnion([
            "cloudflare.com", "challenges.cloudflare.com",
            "appleid.apple.com", "accounts.google.com",
            "login.live.com", "x.com", "twitter.com",
            "github.com", "auth0.com", "okta.com",
        ])
        return Array(hosts).sorted()
    }

    /// 最小安全追踪规则集（仅常见第三方广告/统计脚本，绝不触碰社交/登录/CDN）。
    static let defaultTrackerDomains: [String] = [
        "doubleclick.net",
        "googlesyndication.com",
        "google-analytics.com",
        "googletagmanager.com",
        "scorecardresearch.com",
        "taboola.com",
        "outbrain.com",
    ]

    static func isHostAllowlisted(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return allowlistedHosts.contains { allowed in
            host == allowed || host.hasSuffix("." + allowed)
        }
    }

    static func toggleTemporaryBypass(for host: String?) {
        guard let host = host?.lowercased(), !host.isEmpty else { return }
        var set = allowlistedHosts
        if set.contains(host) {
            set.remove(host)
        } else {
            set.insert(host)
        }
        allowlistedHosts = set
    }

    /// 供 SpaceValidator 与自检使用：检查当前规则是否误含 AI/认证受保护域。
    static func hasAuthConflict() -> Bool {
        let protected = protectedDomains
        return defaultTrackerDomains.contains { tracker in
            protected.contains { p in tracker == p || tracker.hasSuffix("." + p) || p.hasSuffix("." + tracker) }
        }
    }

    static func buildSafeRulesJSON(trackerDomains: [String] = defaultTrackerDomains) -> String {
        let protected = protectedDomains
        let safeDomains = trackerDomains.filter { domain in
            let d = domain.lowercased()
            return !protected.contains { p in d == p || d.hasSuffix("." + p) || p.hasSuffix("." + d) }
        }
        var rules: [[String: Any]] = safeDomains.map { domain in
            [
                "trigger": [
                    "url-filter": "^https?://([^/]+\\.)?\(NSRegularExpression.escapedPattern(for: domain))/",
                    "load-type": ["third-party"],
                ],
                "action": ["type": "block"],
            ]
        }
        for host in allowlistedHosts.sorted() {
            rules.append([
                "trigger": [
                    "url-filter": ".*",
                    "if-top-url": ["^https?://([^/]+\\.)?\(NSRegularExpression.escapedPattern(for: host))/"],
                ],
                "action": ["type": "ignore-previous-rules"],
            ])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }

    static func prepare() async {
        let store = WKContentRuleListStore.default()
        try? await store?.removeContentRuleList(forIdentifier: "com.ema.kairo.tracking-blocker.v1")
        try? await store?.removeContentRuleList(forIdentifier: "com.ema.kairo.tracking-blocker.v2")

        guard isEnabled else {
            cachedRuleList = nil
            activeRuleCount = 0
            lastError = nil
            try? await store?.removeContentRuleList(forIdentifier: ruleListIdentifier)
            return
        }

        let previousList = cachedRuleList
        let json = buildSafeRulesJSON()
        guard let store else { return }
        do {
            let compiled = try await store.compileContentRuleList(forIdentifier: ruleListIdentifier, encodedContentRuleList: json)
            cachedRuleList = compiled
            activeRuleCount = defaultTrackerDomains.count + allowlistedHosts.count
            lastCompiledAt = Date()
            lastError = nil
        } catch {
            // 编译失败自动回滚到上一份可用规则，绝不让浏览器崩溃或白屏。
            cachedRuleList = previousList
            lastError = error.localizedDescription
        }
    }
}
