import Foundation
import WebKit

/// 应用启动与运行参数自检日志（纯本地脱敏诊断）：
/// 按启动顺序记录各核心模块（应用锁、加密存储、订阅、Core 内核、WebKit 代理绑定、
/// 指纹策略、内容拦截、页面阶段）的生效状态与异常原因，方便用户一键复制排查。
///
/// 安全边界：
/// - 绝不记录订阅链接、节点 Host/Port/密码/UUID、Cookie、API Key 或聊天内容；
/// - 对外部传入的错误文本执行脱敏，剥离 URL Query/Fragment 与凭据片段。
@MainActor
final class RuntimeAuditLog: ObservableObject {
    static let shared = RuntimeAuditLog()

    enum Status: String {
        case ok = "OK"
        case inactive = "未启用"
        case warn = "WARN"
        case error = "ERR"
    }

    struct Entry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let module: String
        let status: Status
        let detail: String
    }

    private(set) var appLaunchedAt: Date = Date()
    private(set) var entries: [Entry] = []
    private let maxEntries = 120

    private init() {}

    func record(module: String, status: Status, detail: String) {
        let cleanDetail = SwitchDiagnostics.sanitize(detail)
        if entries.count >= maxEntries {
            entries.removeFirst(entries.count - maxEntries + 1)
        }
        entries.append(Entry(timestamp: Date(), module: module, status: status, detail: cleanDetail))
    }

    func resetForTesting() {
        appLaunchedAt = Date()
        entries.removeAll()
    }

    func exportReport(
        store: SpaceStore,
        subscriptionStore: SubscriptionStore,
        lockController: AppLockController,
        browserState: BrowserState? = nil
    ) -> String {
        let fmt = ISO8601DateFormatter()
        let shortVer = AppVersion.current
        let buildVer = AppVersion.build
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString

        let faceIDLock = UserDefaults.standard.bool(forKey: "faceIDLock")
        let httpsOnly = UserDefaults.standard.object(forKey: "httpsOnly") as? Bool ?? true
        let authCap = lockController.capabilityStatus()

        let spacesURL = SecureFileStore.protectedConfigURL(filename: "spaces.json")
        let subsURL = SecureFileStore.protectedConfigURL(filename: "subscriptions.json")
        let logURL = CrashTrace.logURL()

        var lines: [String] = []
        lines.append("=== Kairo 启动与运行参数自检日志 ===")
        lines.append("版本：v\(shortVer) (Build \(buildVer))")
        lines.append("系统：\(osVer)")
        lines.append("启动时间：\(fmt.string(from: appLaunchedAt))")
        lines.append("导出时间：\(fmt.string(from: Date()))")
        lines.append("")

        lines.append("[1. 模块生效与健康状态]")
        lines.append("• 应用锁 (AppLock): \(faceIDLock ? "已启用" : "未启用") | unlocked=\(lockController.isUnlocked) | bio=\(authCap.biometryAvailable) (\(authCap.biometryKind.rawValue)) | passcode=\(authCap.devicePasscodeAvailable) | err=\(lockController.lockErrorMessage ?? "无")")

        let spacesEncrypted = SecureFileStore.isEncrypted(spacesURL)
        let spacesStatus = store.persistenceError == nil ? "正常" : "锁定/错误: \(SwitchDiagnostics.sanitize(store.persistenceError ?? ""))"
        lines.append("• 空间存储 (SpaceStore): \(spacesStatus) | spaces=\(store.spaces.count) | encrypted=\(spacesEncrypted)")

        let subsEncrypted = SecureFileStore.isEncrypted(subsURL)
        let totalNodes = subscriptionStore.subscriptions.reduce(0) { $0 + $1.nodes.count }
        let subsStatus = subscriptionStore.persistenceError == nil ? "正常" : "锁定/错误: \(SwitchDiagnostics.sanitize(subscriptionStore.persistenceError ?? ""))"
        lines.append("• 订阅存储 (SubscriptionStore): \(subsStatus) | subs=\(subscriptionStore.subscriptions.count) | nodes=\(totalNodes) | encrypted=\(subsEncrypted)")

        let logValid = !FileManager.default.fileExists(atPath: logURL.path) || CrashTrace.isValidLogFile(logURL)
        lines.append("• 轨迹日志 (CrashTrace): valid=\(logValid) | lastError=\(CrashTrace.lastError?.localizedDescription ?? "无")")

        lines.append("• HTTPS-Only 升级: \(httpsOnly ? "生效" : "未启用")")
        lines.append("• 内容拦截 (ContentBlocker): \(ContentBlocker.isEnabled ? "已启用" : "未启用") | rules=\(ContentBlocker.activeRuleCount) | allowlist=\(ContentBlocker.allowlistedHosts.count) | err=\(ContentBlocker.lastError ?? "无")")
        lines.append("• 外部 VPN 检测: state=\(store.externalVPNReport.state.rawValue) | ifaces=\(store.externalVPNReport.interfaces.isEmpty ? "无" : store.externalVPNReport.interfaces.joined(separator: ","))")

        let snap = CoreManager.shared.activeSnapshot()
        let coreErr = CoreManager.shared.lastError.map(SwitchDiagnostics.sanitize) ?? "无"
        lines.append("• 本地内核 (CoreManager): state=\(snap.state.label) | port=\(snap.port.map(String.init) ?? "-") | netChanged=\(CoreManager.shared.networkChangedSinceVerification) | lastErr=\(coreErr)")

        lines.append("")
        lines.append("[2. 当前活动空间运行参数]")
        if let active = store.activeSpace {
            let ds = WKWebsiteDataStore(forIdentifier: active.dataStoreID)
            let proxyCount = ds.proxyConfigurations.count
            let storeBound = ds.identifier?.uuidString.lowercased() == active.dataStoreID.uuidString.lowercased()
            let failoverDisabled = !ds.proxyConfigurations.isEmpty && ds.proxyConfigurations.allSatisfy { !$0.allowFailover }
            lines.append("• 空间: \(active.name) | ai=\(active.ai.rawValue) | proxyEnabled=\(active.proxyEnabled) | proxyKind=\(active.proxy.kind.rawValue) | transitHop=\(active.proxy.transitNodeLabel != nil)")
            lines.append("• 地区/指纹: declaredCountry=\(active.proxy.country ?? "--") | pinnedCountry=\(active.pinnedExitCountry ?? "--") | uaKind=\(active.fingerprint.userAgentKind.rawValue) | tz=\(active.fingerprint.timeZoneID) | lang=\(active.fingerprint.language)")
            lines.append("• 网络与会话: ipv6=\(active.proxy.enableIPv6 ?? false) | sessionSeed=\(active.proxy.sessionSeed?.isEmpty == false ? "已配置" : "自动") | webZoom=\(active.webZoomPercent ?? 100)% | accountDetected=\(active.accountEmail?.isEmpty == false)")
            lines.append("• 安全开关: lockdownMode=\(active.lockdownMode) | canvasFarbling=\(active.canvasFarbling) | dataStoreBound=\(storeBound) | webKitProxyCount=\(proxyCount) | allowFailoverDisabled=\(failoverDisabled)")
            if let bs = browserState {
                let st = bs.readyStages
                lines.append("• 浏览器阶段: coreReady=\(st.coreReady) | localProxyReady=\(st.localProxyReady) | exitVerified=\(st.exitVerified) | pageReady=\(st.pageReady) | chatTransportReady=\(st.chatTransportReady)")
                lines.append("• 页面状态: isLoading=\(bs.isLoading) | blockedAI=\(bs.blockedAI ?? "无") | sessionIssue=\(bs.sessionIssue.map(SwitchDiagnostics.sanitize) ?? "无")")
            }
        } else {
            lines.append("• 当前无活动空间")
        }

        lines.append("")
        lines.append("[3. 启动与运行关键事件时间线（最近 \(entries.count) 条）]")
        if entries.isEmpty {
            lines.append("- 暂无运行事件记录")
        } else {
            for entry in entries {
                lines.append("- [\(fmt.string(from: entry.timestamp))] [\(entry.status.rawValue)] \(entry.module): \(entry.detail)")
            }
        }

        return lines.joined(separator: "\n")
    }
}
