import Foundation
import WebKit

/// 规则拦截器（已停用第三方域拦截，仅负责清理历史缓存规则，避免误伤 Meta / AI 登录与反爬脚本）。
@MainActor
enum ContentBlocker {
    private(set) static var cachedRuleList: WKContentRuleList? = nil

    static func prepare() async {
        cachedRuleList = nil
        let store = WKContentRuleListStore.default()
        try? await store?.removeContentRuleList(forIdentifier: "com.ema.kairo.tracking-blocker.v1")
        try? await store?.removeContentRuleList(forIdentifier: "com.ema.kairo.tracking-blocker.v2")
    }
}
