import Foundation
import WebKit

/// 基于 WebKit 原生 WKContentRuleList 的底层追踪拦截器（参考 Line Browser / Aura Browser）。
/// 在 C++ 网络层直接拦截第三方分析与行为录制脚本，不注入额外 JS，
/// 且严格只匹配 load-type: third-party 的已知追踪域名，绝不误伤 AI 主站、OAuth 登录或 Cloudflare 验证。
@MainActor
enum ContentBlocker {
    private static let ruleIdentifier = "com.ema.kairo.tracking-blocker.v1"
    private(set) static var cachedRuleList: WKContentRuleList?

    private static let rulesJSON: String = {
        let trackerDomains = [
            "google-analytics\\.com",
            "googletagmanager\\.com",
            "doubleclick\\.net",
            "googlesyndication\\.com",
            "segment\\.io",
            "segment\\.com",
            "mixpanel\\.com",
            "amplitude\\.com",
            "hotjar\\.com",
            "clarity\\.ms",
            "fullstory\\.com",
            "heapanalytics\\.com",
            "sentry\\.io",
            "bugsnag\\.com",
            "facebook\\.net",
            "connect\\.facebook\\.net",
            "analytics\\.tiktok\\.com"
        ]
        let rules: [[String: Any]] = trackerDomains.map { domain in
            [
                "trigger": [
                    "url-filter": "^https?://([^/]+\\.)?\(domain)(/|:|$)",
                    "load-type": ["third-party"],
                    "resource-type": ["script", "image", "raw"]
                ],
                "action": [
                    "type": "block"
                ]
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return json
    }()

    /// 在创建 WKWebView 前预编译（或从系统缓存加载）规则列表，确保同步建 View 时直接可用。
    static func prepare() async {
        if cachedRuleList != nil { return }
        let store = WKContentRuleListStore.default()
        if let existing = try? await store?.contentRuleList(forIdentifier: ruleIdentifier) {
            cachedRuleList = existing
            return
        }
        if let compiled = try? await store?.compileContentRuleList(
            forIdentifier: ruleIdentifier,
            encodedContentRuleList: rulesJSON
        ) {
            cachedRuleList = compiled
        }
    }
}
