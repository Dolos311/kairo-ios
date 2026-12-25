import SwiftUI
import WebKit

/// 一个空间的完整浏览器。
/// 这不是壳：里面是真的 WKWebView，跑的是 muse.ai 的完整网页，
/// 登录、对话、设置都在网页里完成，和 Safari 里打开一样。
/// 打开顺序：先给这个空间的数据仓库配好它自己的代理并测通，
/// 再创建 WebView；代理没配好就不建 WebView，直接显示离线。
///
/// 界面语言和浏览器语言是两回事：
/// App 界面是中文；浏览器里（指纹、时区、语言）是英文 en-US，
/// 这是指纹一致性需要的，改成中文反而会让账号被关联。
struct SpaceReadyStages: Equatable {
    var coreReady: Bool = false
    var localProxyReady: Bool = false
    var exitVerified: Bool = false
    var pageReady: Bool = false
    var chatTransportReady: Bool = false

    var canMountWebView: Bool { coreReady && localProxyReady && exitVerified }
}

@MainActor
final class BrowserState: ObservableObject {
    weak var webView: WKWebView?
    @Published var urlString: String = "https://muse.ai/"
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    /// 导航守卫拦下的那个 AI（比如在 Muse 空间里点了 ChatGPT 的链接，
    /// 这里就是 "ChatGPT"），界面弹提示用。
    @Published var blockedAI: String?
    @Published var sessionIssue: String?
    @Published var readyStages = SpaceReadyStages()
    @Published private(set) var switchGeneration: UInt64 = 0
    @Published private(set) var proxyAttemptGeneration: UInt64 = 0

    func bumpProxyAttemptGeneration() {
        proxyAttemptGeneration &+= 1
    }

    func prepareForSpaceSwitch(homepageURL: String) {
        switchGeneration &+= 1
        proxyAttemptGeneration &+= 1
        webView?.stopLoading()
        webView = nil
        progress = 0
        isLoading = false
        sessionIssue = nil
        blockedAI = nil
        readyStages = SpaceReadyStages()
        canGoBack = false
        canGoForward = false
        urlString = homepageURL
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }


    func load(urlString raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = url.host?.lowercased(), !host.isEmpty,
              host != "localhost", !host.hasSuffix(".localhost"),
              host != "127.0.0.1", host != "0.0.0.0", host != "::1",
              !host.hasPrefix("169.254."),
              let webView else { return }
        urlString = url.absoluteString
        var req = URLRequest(url: url)
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        webView.load(req)
    }
}

struct BrowserView: View {
    let space: Space
    @ObservedObject var browserState: BrowserState
    /// 左上角设置按钮：没账号 / 离线时唯一的入口，新用户靠它进设置。
    let onSettings: () -> Void
    /// 协议节点要先起内核，才能找到节点配置。
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var loadError: String?
    @State private var driftedIP: (oldIP: String, newIP: String)?
    @State private var statusText: String = "正在准备安全网络…"
    @State private var isRecoveringProxy = false
    @State private var isSwitchingBackup = false
    @State private var recoveryNonce: UInt64 = 0
    @State private var quickExitTask: Task<Void, Never>?
    @State private var foregroundRecoveryTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            if let errorText = loadError {
                ContentUnavailableView {
                    Label("空间离线", systemImage: "wifi.slash")
                } description: {
                    Text(errorText)
                } actions: {
                    if space.proxy.kind != .none {
                        Button {
                            guard !isRecoveringProxy else { return }
                            isRecoveringProxy = true
                            statusText = "正在恢复本地安全代理…"
                            Task {
                                let result = await store.recoverProxy(for: space.id, subscriptionStore: subscriptionStore)
                                guard store.activeSpaceID == space.id else {
                                    isRecoveringProxy = false
                                    return
                                }
                                if result.succeeded {
                                    loadError = nil
                                    driftedIP = nil
                                    recoveryNonce &+= 1
                                } else {
                                    let vpnHint = result.externalVPN.state == .suspected
                                        ? "\n\n提示：\(result.externalVPN.summary)"
                                        : ""
                                    loadError = "\(result.message)（阶段：\(result.stage)）\n这个空间保持离线，不会直连。\(vpnHint)"
                                }
                                isRecoveringProxy = false
                            }
                        } label: {
                            if isRecoveringProxy {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("正在恢复代理…")
                                }
                            } else {
                                Text("重新打开代理")
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(isRecoveringProxy || isSwitchingBackup)

                        Button {
                            guard !isSwitchingBackup else { return }
                            isSwitchingBackup = true
                            Task {
                                let res = await store.switchToBackupNodeInSameRegion(
                                    for: space.id,
                                    subscriptionStore: subscriptionStore,
                                    speedTestStore: speedTestStore
                                )
                                guard store.activeSpaceID == space.id else {
                                    isSwitchingBackup = false
                                    return
                                }
                                RuntimeAuditLog.shared.record(
                                    module: "BackupSwitch",
                                    status: res.switched ? .ok : .warn,
                                    detail: res.message
                                )
                                if res.switched {
                                    loadError = nil
                                    driftedIP = nil
                                    recoveryNonce &+= 1
                                } else {
                                    loadError = res.message
                                }
                                isSwitchingBackup = false
                            }
                        } label: {
                            if isSwitchingBackup {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("正在切换同地区节点…")
                                }
                            } else {
                                Text("切换到同地区可用节点")
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(isRecoveringProxy || isSwitchingBackup)
                    }
                    Button("打开设置") { onSettings() }
                        .buttonStyle(.glass)
                }
                .padding(24)
                .liquidGlassBar()
                .padding(.horizontal, 20)
            } else if let drift = driftedIP {
                ContentUnavailableView {
                    Label("出口 IP 已变化", systemImage: "exclamationmark.triangle.fill")
                } description: {
                    Text("原锚定 IP：\(drift.oldIP)\n当前出口 IP：\(drift.newIP)\n\n节点在后台切换了出口 IP（或你更换了节点）。继续使用将更新锚定 IP；若担心风控，建议换回原节点。")
                } actions: {
                    Button("继续并使用新 IP") {
                        store.updatePinnedExitIP(drift.newIP, countryCode: nil, for: space.id)
                        driftedIP = nil
                        browserState.readyStages.exitVerified = true
                    }
                    .buttonStyle(.glassProminent)
                    Button("去设置更换节点") { onSettings() }
                        .buttonStyle(.glass)
                }
                .padding(24)
                .liquidGlassBar()
                .padding(.horizontal, 20)
            } else if browserState.readyStages.canMountWebView {
                ZStack(alignment: .top) {
                    MuseWebView(space: space, state: browserState, onAccountDetected: { email in
                    store.updateAccountEmail(email, for: space.id)
                }, onProcessTerminate: {
                    let expectedSpaceID = space.id
                    let expectedSwitchGen = browserState.switchGeneration
                    let expectedAttemptGen = browserState.proxyAttemptGeneration
                    Task {
                        let result = await store.recoverProxy(for: expectedSpaceID, subscriptionStore: subscriptionStore)
                        guard !Task.isCancelled,
                              store.activeSpaceID == expectedSpaceID,
                              browserState.switchGeneration == expectedSwitchGen,
                              browserState.proxyAttemptGeneration == expectedAttemptGen else { return }
                        if result.succeeded {
                            browserState.reload()
                        } else {
                            browserState.readyStages = SpaceReadyStages()
                            loadError = "\(result.message)（阶段：\(result.stage)）\n当前空间保持离线，不会直连。"
                        }
                    }
                })
                    .id(proxySignature)
                    .ignoresSafeArea(edges: .bottom)
                    if let collisions = store.exitIPCollisions[space.id], !collisions.isEmpty {
                        Label("出口 IP 与「\(collisions.joined(separator: "、"))」相同，注意防关联", systemImage: "exclamationmark.shield")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .liquidGlassBar()
                            .padding(.top, 8)
                    }
                }
            } else {
                ProgressView(statusText)
            }


        }
        // 代理签名：空间、开关、节点、首页任一变了，都要重新配代理、重建 WebView。
        // 之前 .task 没有 id，换空间 / 开关代理时不重新跑，代理配不上——
        // 这是个真 bug，这次一起修了。
        .task(id: proxySignature) {
            let expectedSpaceID = space.id
            let expectedGen = browserState.switchGeneration
            browserState.bumpProxyAttemptGeneration()
            let expectedAttemptGen = browserState.proxyAttemptGeneration
            browserState.readyStages = SpaceReadyStages()
            loadError = nil
            driftedIP = nil
            statusText = "正在检测网络边界并启动安全代理…"
            _ = store.refreshExternalVPNCheck(for: space.id)
            CrashTrace.log("BrowserView.task start id=\(space.id.uuidString)")
            do {
                guard space.proxyEnabled, space.proxy.kind != .none else {
                    throw ProxyManager.ProxyError.noProxyConfigured
                }
                let currentNode: ProxyNode? = {
                    guard space.proxy.kind == .local else { return nil }
                    if let subID = UUID(uuidString: space.proxy.subscriptionID ?? ""),
                       let label = space.proxy.nodeLabel,
                       let live = subscriptionStore.node(subscriptionID: subID, label: label) {
                        return live
                    }
                    return space.lastAppliedNode
                }()

                // 阶段 1：coreReady
                if space.proxy.kind == .local {
                    guard let node = currentNode else {
                        throw ProxyManager.ProxyError.proxyUnreachable("未找到绑定节点配置")
                    }
                    let transitNode = store.resolveTransitNode(for: space, subscriptionStore: subscriptionStore)
                    try await CoreManager.shared.startCore(for: space, node: node, transitNode: transitNode)
                    let portAlive = await SpeedTester.tcpLatency(host: "127.0.0.1", port: CoreManager.spacePort, timeout: 0.4) != nil
                    guard portAlive else {
                        throw ProxyManager.ProxyError.proxyUnreachable("本地内核端口未响应")
                    }
                }
                guard !Task.isCancelled, store.activeSpaceID == expectedSpaceID, browserState.switchGeneration == expectedGen else { return }
                browserState.readyStages.coreReady = true
                RuntimeAuditLog.shared.record(module: "Core", status: .ok, detail: "proxyKind=\(space.proxy.kind.rawValue) coreReady=true")

                // 阶段 2：localProxyReady（绑定数据仓库代理配置）
                statusText = "正在绑定数据仓库代理…"
                await ContentBlocker.prepare()
                let dataStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
                let configs = try ProxyManager.proxyConfigurations(for: space.proxy)
                dataStore.proxyConfigurations = configs
                guard !dataStore.proxyConfigurations.isEmpty else {
                    throw ProxyManager.ProxyError.proxyUnreachable("数据仓库代理绑定为空")
                }
                browserState.readyStages.localProxyReady = true
                RuntimeAuditLog.shared.record(module: "WebKitProxy", status: .ok, detail: "boundCount=\(dataStore.proxyConfigurations.count) blockerEnabled=\(ContentBlocker.isEnabled)")

                // 阶段 3：exitVerified（优先使用带有效期+网络监听的验证缓存，避免重复耗时全量测速）
                let alreadyVerifiedFromOnboarding = (space.pinnedExitIP != nil && space.pinnedExitCountry != nil)
                    && (currentNode.map { CoreManager.shared.isNodeVerifiedInSession($0, expectedExitIP: space.pinnedExitIP) } ?? false)
                    && space.fingerprint.isCoherent(with: space.pinnedExitCountry)

                if alreadyVerifiedFromOnboarding {
                    SwitchDiagnostics.shared.markProxyApplied(
                        spaceID: space.id,
                        dataStoreID: space.dataStoreID,
                        healthPassed: true,
                        summary: "fast-resume ttl-cache"
                    )
                    guard !Task.isCancelled, store.activeSpaceID == expectedSpaceID, browserState.switchGeneration == expectedGen else { return }
                    browserState.readyStages.exitVerified = true

                    // 后台轻校验出口 IP 是否漂移或落入限制区；一旦失败立即断网并失效缓存。
                    let fastResumeSeq = store.switchSeq
                    quickExitTask?.cancel()
                    quickExitTask = Task {
                        let quick = await ProxyManager.quickExitIPCheck(proxy: space.proxy)
                        guard !Task.isCancelled,
                              store.isCurrentSwitch(fastResumeSeq, spaceID: expectedSpaceID),
                              browserState.switchGeneration == expectedGen,
                              browserState.proxyAttemptGeneration == expectedAttemptGen else { return }
                        if quick.ip == nil && quick.countryCode == nil {
                            if let currentNode { CoreManager.shared.invalidateNodeVerification(for: currentNode) }
                            CoreManager.shared.stopCore(for: space)
                            dataStore.proxyConfigurations = []
                            browserState.readyStages = SpaceReadyStages()
                            SwitchDiagnostics.shared.recordError(spaceID: space.id, category: "fast_resume_probe_failed", summary: "quickExitIPCheck failed")
                            loadError = "代理快速恢复校验失败，已自动断开连接（绝不直连）。"
                            return
                        }
                        if let cc = quick.countryCode {
                            if let reason = AIRegionPolicy.blockedReason(for: cc) {
                                if let currentNode { CoreManager.shared.invalidateNodeVerification(for: currentNode) }
                                CoreManager.shared.stopCore(for: space)
                                dataStore.proxyConfigurations = []
                                browserState.readyStages = SpaceReadyStages()
                                SwitchDiagnostics.shared.recordError(spaceID: space.id, category: "region_blocked", summary: reason)
                                loadError = "\(reason) 已断开连接，不会直连。"
                                return
                            }
                            if !space.fingerprint.isCoherent(with: cc) {
                                if let currentNode { CoreManager.shared.invalidateNodeVerification(for: currentNode) }
                                CoreManager.shared.stopCore(for: space)
                                dataStore.proxyConfigurations = []
                                browserState.readyStages = SpaceReadyStages()
                                SwitchDiagnostics.shared.recordError(spaceID: space.id, category: "coherence_failed", summary: "cc=\(cc)")
                                loadError = "实际出口地区（\(cc)）与指纹时区不一致，已断开连接。"
                                return
                            }
                        }
                        if let newIP = quick.ip, let oldIP = space.pinnedExitIP, !oldIP.isEmpty, newIP != oldIP {
                            if let currentNode { CoreManager.shared.invalidateNodeVerification(for: currentNode) }
                            browserState.readyStages.exitVerified = false
                            driftedIP = (oldIP: oldIP, newIP: newIP)
                        }
                    }
                    return
                }

                statusText = "正在校验出口 IP 与地区一致性…"
                let expectedSwitchSeq = store.switchSeq
                CrashTrace.log("BrowserView.task IPPurityCheck")
                let purity = await ProxyManager.checkIPPurity(proxy: space.proxy)
                guard !Task.isCancelled, store.isCurrentSwitch(expectedSwitchSeq, spaceID: expectedSpaceID) else { return }
                let isProbeTimeoutOnly = purity.exitIP == nil
                    && purity.countryCode == nil
                    && (purity.blockedReason?.contains("多源 IP 检测均不可达或超时") == true)
                if !purity.isAllowed {
                    if isProbeTimeoutOnly {
                        // 第三方查 IP 站超时但代理隧道可能正常：先实测目标 AI 首页可达性，避免误杀慢节点。
                        let homepageFailure = await ProxyManager.healthCheckFailure(proxy: space.proxy, urlString: space.homepageURL)
                        if let homepageFailure {
                            CoreManager.shared.stopCore(for: space)
                            dataStore.proxyConfigurations = []
                            RuntimeAuditLog.shared.record(module: "ExitVerify", status: .error, detail: "ipProbeTimeout+homepageFail=\(homepageFailure)")
                            throw ProxyManager.ProxyError.proxyUnreachable(homepageFailure)
                        }
                        RuntimeAuditLog.shared.record(module: "ExitVerify", status: .warn, detail: "ipProbeTimeout_homepageOK_keepProxy")
                    } else {
                        CoreManager.shared.stopCore(for: space)
                        dataStore.proxyConfigurations = []
                        throw ProxyManager.ProxyError.unsupportedRegion(purity.blockedReason ?? "出口 IP 未通过安全校验，已断开")
                    }
                }
                if let cc = purity.countryCode, !space.fingerprint.isCoherent(with: cc) {
                    CoreManager.shared.stopCore(for: space)
                    dataStore.proxyConfigurations = []
                    throw ProxyManager.ProxyError.coherenceFailed
                }
                CrashTrace.log("BrowserView.task ProxyManager.apply")
                try await ProxyManager.apply(space: space, to: dataStore)
                SwitchDiagnostics.shared.markProxyApplied(
                    spaceID: space.id,
                    dataStoreID: space.dataStoreID,
                    healthPassed: true,
                    summary: purity.summaryText
                )
                if let currentNode {
                    CoreManager.shared.markNodeVerified(currentNode, exitIP: purity.exitIP, countryCode: purity.countryCode)
                }
                if let currentIP = purity.exitIP {
                    if let oldIP = space.pinnedExitIP, !oldIP.isEmpty, oldIP != currentIP {
                        driftedIP = (oldIP: oldIP, newIP: currentIP)
                        return
                    } else {
                        store.updatePinnedExitIP(currentIP, countryCode: purity.countryCode, for: space.id)
                    }
                }
                guard !Task.isCancelled,
                      store.isCurrentSwitch(expectedSwitchSeq, spaceID: expectedSpaceID),
                      browserState.switchGeneration == expectedGen else { return }
                CrashTrace.log("BrowserView.task exitVerified=true")
                browserState.readyStages.exitVerified = true
                RuntimeAuditLog.shared.record(module: "ExitVerify", status: .ok, detail: "country=\(purity.countryCode ?? "--")")

            } catch {
                guard !Task.isCancelled,
                      store.activeSpaceID == expectedSpaceID,
                      browserState.switchGeneration == expectedGen else { return }
                let nsErr = error as NSError
                SwitchDiagnostics.shared.recordError(
                    spaceID: space.id,
                    category: "proxy_setup",
                    code: nsErr.code,
                    summary: error.localizedDescription
                )
                // 失败要写原因：内核哪一步失败、节点为什么不通，
                // 都在 error 里，别只写一句“代理没准备好”。
                let vpnReport = ProxyManager.detectExternalVPN()
                let vpnHint = vpnReport.state == .suspected
                    ? "\n\n提示：\(vpnReport.summary)。"
                    : ""
                RuntimeAuditLog.shared.record(module: "SpaceProxy", status: .error, detail: error.localizedDescription)
                loadError = space.proxyEnabled
                    ? error.localizedDescription + "这个空间保持离线，不会直连。" + vpnHint
                    : "代理是关闭的，打开代理后才能联网。"
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            _ = store.refreshExternalVPNCheck(for: space.id)
            guard space.proxyEnabled, space.proxy.kind != .none else { return }
            let targetSpaceID = space.id
            let targetStoreID = space.dataStoreID
            let resolvedNode: ProxyNode? = {
                guard space.proxy.kind == .local else { return nil }
                if let subID = UUID(uuidString: space.proxy.subscriptionID ?? ""),
                   let label = space.proxy.nodeLabel,
                   let live = subscriptionStore.node(subscriptionID: subID, label: label) {
                    return live
                }
                return space.lastAppliedNode
            }()
            let expectedSwitchGen = browserState.switchGeneration
            let expectedAttemptGen = browserState.proxyAttemptGeneration
            foregroundRecoveryTask?.cancel()
            foregroundRecoveryTask = Task {
                guard !Task.isCancelled,
                      store.activeSpaceID == targetSpaceID,
                      browserState.switchGeneration == expectedSwitchGen,
                      browserState.proxyAttemptGeneration == expectedAttemptGen else { return }
                var needsFullRecover = CoreManager.shared.networkChangedSinceVerification
                    || WKWebsiteDataStore(forIdentifier: targetStoreID).proxyConfigurations.isEmpty
                if space.proxy.kind == .local, let node = resolvedNode {
                    let transitNode = store.resolveTransitNode(for: space, subscriptionStore: subscriptionStore)
                    let (alive, _) = await CoreManager.shared.ensureSpaceCoreAlive(for: space, node: node, transitNode: transitNode)
                    guard !Task.isCancelled,
                          store.activeSpaceID == targetSpaceID,
                          browserState.switchGeneration == expectedSwitchGen,
                          browserState.proxyAttemptGeneration == expectedAttemptGen else { return }
                    if !alive { needsFullRecover = true }
                }
                if needsFullRecover {
                    let result = await store.recoverProxy(for: targetSpaceID, subscriptionStore: subscriptionStore)
                    guard !Task.isCancelled,
                          store.activeSpaceID == targetSpaceID,
                          browserState.switchGeneration == expectedSwitchGen,
                          browserState.proxyAttemptGeneration == expectedAttemptGen else { return }
                    if !result.succeeded {
                        browserState.readyStages = SpaceReadyStages()
                        loadError = "\(result.message)（阶段：\(result.stage)）\n当前空间保持离线，不会直连。"
                    } else if loadError != nil {
                        loadError = nil
                        driftedIP = nil
                        recoveryNonce &+= 1
                    }
                }
            }
        }
        .alert("这个空间是\(space.ai.label)的", isPresented: Binding(
            get: { browserState.blockedAI != nil },
            set: { if !$0 { browserState.blockedAI = nil } }
        )) {
            Button("知道了", role: .cancel) { browserState.blockedAI = nil }
        } message: {
            Text("刚才那个链接是\(browserState.blockedAI ?? "另一个 AI")的登录页。一个空间只能登录一个 AI，要用它请新建一个空间。")
        }
        .onDisappear {
            quickExitTask?.cancel()
            quickExitTask = nil
            foregroundRecoveryTask?.cancel()
            foregroundRecoveryTask = nil
        }
    }

    /// 代理签名：空间、开关、节点、首页、端口任一变了，都要重新配代理、重建 WebView。
    private var proxySignature: String {
        "\(space.id.uuidString)|\(space.proxyEnabled)|\(space.proxy.kind)|\(space.proxy.nodeLabel ?? "")|\(space.proxy.transitNodeLabel ?? "")|\(space.proxy.enableIPv6 ?? false)|\(space.proxy.sessionSeed ?? "")|\(space.proxy.localPort ?? -1)|\(space.homepageURL)|\(space.lockdownMode)|\(space.canvasFarbling)|\(recoveryNonce)"
    }
}

/// 去追踪参数（Brave / DuckDuckGo 的做法）：链接里跟的 utm_*、fbclid、
/// gclid 这些参数是用来认出“这个人从哪来”的，打开之前就去掉。
/// 只处理主框架导航；页面里的图片、脚本不动。
enum TrackingParams {
    /// 这些参数名直接去掉；utm_ 开头的全部去掉。
    private static let stripped: Set<String> = [
        "fbclid", "gclid", "gbraid", "wbraid", "msclkid", "mc_cid", "mc_eid",
        "_ga", "_gl", "yclid", "dclid", "vero_id", "vero_conv", "igshid",
        "ttclid", "li_fat_id", "srsltid", "gad_source", "utm_id",
        // aloth/trackless-links & sanitize-it 补充分享追踪参数
        "spm", "spm_id_from", "ref_src", "u_code", "sourcetype",
    ]

    /// 去掉追踪参数后的网址；没东西可去返回 nil（原样放行）。
    static func isAuthNavigation(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        if host.hasPrefix("auth.") || host.hasPrefix("login.") || host.hasPrefix("accounts.")
            || host.contains("meta.com") || host.contains("facebook.com") || host.contains("instagram.com")
            || host.contains("appleid.apple.com") || host.contains("login.live.com") {
            return true
        }
        return path.contains("login") || path.contains("auth") || path.contains("oauth")
            || path.contains("callback") || path.contains("verify")
    }

    static func cleaned(_ url: URL) -> URL? {
        guard !isAuthNavigation(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems, !items.isEmpty else { return nil }
        let kept = items.filter { item in
            !stripped.contains(item.name.lowercased())
                && !item.name.lowercased().hasPrefix("utm_")
        }
        guard kept.count != items.count else { return nil }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.url
    }
}

struct MuseWebView: UIViewRepresentable {
    let space: Space
    let state: BrowserState
    var onAccountDetected: ((String) -> Void)? = nil
    var onProcessTerminate: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, space: space, onAccountDetected: onAccountDetected, onProcessTerminate: onProcessTerminate)
    }

    func makeUIView(context: Context) -> WKWebView {
        if #available(iOS 17.0, *) {
            CrashTrace.log("MuseWebView.makeUIView start")
            let webView = WebViewFactory.makeWebView(for: space)
            CrashTrace.log("MuseWebView.makeUIView created")
            guard WebViewFactory.verifyBinding(webView, expected: space.dataStoreID) else {
                webView.loadHTMLString(
                    "<html><head><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"></head><body style=\"font-family:-apple-system, sans-serif; padding:40px 24px; color:#111;\"><h2>空间数据绑定失败</h2><p>浏览器没有拿到这个空间自己的数据仓库，为了安全没有加载网页。请回设置里重新进入这个空间。</p></body></html>",
                    baseURL: nil)
                return webView
            }
            // 代理已在 WebViewFactory 创建 WKWebView 前直接配到 dataStore 上，这里只读回确认，不二次写 webView.configuration。
            CrashTrace.log("MuseWebView.makeUIView proxyCheck")
            let expectedStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
            guard !expectedStore.proxyConfigurations.isEmpty else {
                webView.loadHTMLString(
                    "<html><head><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\"></head><body style=\"font-family:-apple-system, sans-serif; padding:40px 24px; color:#111;\"><h2>代理没有配上</h2><p>这个空间的代理没有配到浏览器上，为了安全没有加载网页。请回设置里重新进入这个空间，或者换一个节点再试。</p></body></html>",
                    baseURL: nil)
                return webView
            }
            webView.pageZoom = CGFloat(space.webZoomPercent ?? 100) / 100.0
            webView.navigationDelegate = context.coordinator
            webView.uiDelegate = context.coordinator
            webView.configuration.userContentController.removeScriptMessageHandler(forName: "kairoDiag")
            webView.configuration.userContentController.add(context.coordinator, name: "kairoDiag")
            context.coordinator.attach(to: webView)
            // BrowserState 是 @MainActor，makeUIView 不是，用 Task 包一下。
            CrashTrace.log("BrowserView.makeUIView load \(space.ai.rawValue)")
            state.webView = webView
            SwitchDiagnostics.shared.markWebViewCreated(spaceID: space.id, dataStoreID: space.dataStoreID)
            // 新 WebView 从这个空间自己的 AI 首页打开（Muse 就是 muse.ai，
            // ChatGPT 就是 chatgpt.com，自定义就是用户填的网址）。
            let initialURL = URL(string: space.homepageURL) ?? URL(string: "https://muse.ai/")!
            var initialReq = URLRequest(url: initialURL)
            initialReq.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            SwitchDiagnostics.shared.markFirstRequest(spaceID: space.id, sanitizedURL: initialURL.absoluteString)
            webView.load(initialReq)
            return webView
        } else {
            return WKWebView()
        }
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let targetZoom = CGFloat(space.webZoomPercent ?? 100) / 100.0
        if abs(uiView.pageZoom - targetZoom) > 0.001 {
            uiView.pageZoom = targetZoom
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        // 切走或销毁视图时停止加载、注销脚本消息桥并解绑代理，绝不清空 WKWebsiteDataStore（保留登录态静默封存）。
        SwitchDiagnostics.shared.markOldWebViewStopped(spaceID: coordinator.space.id)
        uiView.stopLoading()
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "kairoDiag")
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        coordinator.detach()
        if coordinator.matchesStateWebView(uiView) {
            coordinator.clearStateWebView()
        }
        SwitchDiagnostics.shared.markOldWebViewDismantled(spaceID: coordinator.space.id)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        /// 支持 OAuth / 第三方登录弹窗（window.open / target="_blank"），在当前空间内加载并受导航守卫约束。
        /// 判断弹窗链接是否属于受限 OAuth / 认证或当前 AI 域（保持在当前 Space 隔离容器内加载）。
        static func isConfinedAuthOrAIHost(_ url: URL, currentAI: AIProvider, customHost: String?) -> Bool {
            guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
            if currentAI.chatHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
            if let ch = customHost?.lowercased(), !ch.isEmpty, (host == ch || host.hasSuffix("." + ch)) { return true }
            let knownAuthSuffixes = [
                "accounts.google.com", "accounts.youtube.com", "myaccount.google.com",
                "appleid.apple.com", "github.com", "login.microsoftonline.com",
                "meta.com", "facebook.com", "fbcdn.net"
            ]
            if knownAuthSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
            let authPrefixes = ["auth.", "login.", "oauth.", "sso.", "id.", "accounts."]
            return authPrefixes.contains(where: { host.hasPrefix($0) })
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil,
               let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               (scheme == "https" || scheme == "http"),
               url.host?.isEmpty == false {
                if let other = AIProvider.otherAI(for: url, current: space.ai, customHost: space.customHost) {
                    Task { @MainActor in state.blockedAI = other.label }
                } else if Self.isConfinedAuthOrAIHost(url, currentAI: space.ai, customHost: space.customHost) {
                    webView.load(navigationAction.request)
                } else {
                    Task { @MainActor in
                        UIApplication.shared.open(url)
                    }
                }
            }
            return nil
        }
        private let state: BrowserState
        let space: Space
        private let onAccountDetected: ((String) -> Void)?
        private let onProcessTerminate: (() -> Void)?
        private weak var attachedWebView: WKWebView?
        private var progressObservation: NSKeyValueObservation?
        private var lastAlignedURL: URL?
        private var upgradedHTTPPaths: Set<String> = []

        init(state: BrowserState, space: Space, onAccountDetected: ((String) -> Void)? = nil, onProcessTerminate: (() -> Void)? = nil) {
            self.state = state
            self.space = space
            self.onAccountDetected = onAccountDetected
            self.onProcessTerminate = onProcessTerminate
        }

        @MainActor
        func matchesStateWebView(_ webView: WKWebView) -> Bool {
            state.webView === webView
        }

        @MainActor
        func clearStateWebView() {
            state.webView = nil
        }

        /// 主框架导航的守门员，只拦两件事，别的都放行：
        /// 1. 链接里带的追踪参数（utm_*、fbclid、gclid……）先去掉，
        ///    再打开干净的网址；
        /// 2. 别的 AI 的登录页：一个空间只能登录一个 AI，
        ///    在 Muse 空间里点开 chatgpt.com 这种，直接拦下并提示。
        /// 子资源（图片、脚本、登录跳转）不动，别把正常登录拦了。
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            // trackless-links 思路：拦截网页试图拉起本地第三方 App 的自定义 Scheme，防止跳出独立隔离空间。
            let scheme = (url.scheme ?? "").lowercased()
            if !["http", "https", "about", "blob", "data"].contains(scheme) {
                decisionHandler(.cancel)
                return
            }
            // 强制防 HTTP 降级重定向（HTTPS-Only）：仅对主框架执行升级跳转；子框架明文 http:// 直接拦截，防止把主页面带偏。
            let httpsOnly = UserDefaults.standard.object(forKey: "httpsOnly") as? Bool ?? true
            if scheme == "http" && httpsOnly {
                guard navigationAction.targetFrame?.isMainFrame == true else {
                    decisionHandler(.cancel)
                    return
                }
                let pathKey = "\(url.host?.lowercased() ?? "")\(url.path)"
                if upgradedHTTPPaths.contains(pathKey) {
                    decisionHandler(.cancel)
                    let host = url.host ?? url.absoluteString
                    Task { @MainActor in
                        state.sessionIssue = "已拦截明文 HTTP 降级重定向：\(host)"
                    }
                    return
                }
                if var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    comps.scheme = "https"
                    if comps.port == 80 { comps.port = nil }
                    if let upgraded = comps.url {
                        if upgradedHTTPPaths.count > 64 { upgradedHTTPPaths.removeAll() }
                        upgradedHTTPPaths.insert(pathKey)
                        decisionHandler(.cancel)
                        var req = navigationAction.request
                        req.url = upgraded
                        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
                        webView.load(req)
                        return
                    }
                }
                decisionHandler(.cancel)
                return
            }
            guard navigationAction.targetFrame?.isMainFrame == true else {
                decisionHandler(.allow)
                return
            }
            if let cleaned = TrackingParams.cleaned(url), cleaned != url {
                decisionHandler(.cancel)
                var cleanedReq = navigationAction.request
                cleanedReq.url = cleaned
                cleanedReq.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
                webView.load(cleanedReq)
                return
            }
            if let other = AIProvider.otherAI(for: url, current: space.ai, customHost: space.customHost) {
                decisionHandler(.cancel)
                Task { @MainActor in state.blockedAI = other.label }
                return
            }
            let currentAcceptLang = navigationAction.request.value(forHTTPHeaderField: "Accept-Language")
            if currentAcceptLang == "en-US,en;q=0.9" {
                if lastAlignedURL == url { lastAlignedURL = nil }
            } else if lastAlignedURL != url,
                      !TrackingParams.isAuthNavigation(url),
                      (navigationAction.request.httpMethod ?? "GET") == "GET",
                      (navigationAction.navigationType == .linkActivated ||
                       navigationAction.navigationType == .reload ||
                       navigationAction.navigationType == .backForward) {
                // 仅对显式用户导航对齐 Accept-Language，放行 OAuth 重定向与 .other 跳转，避免登录页卡顿或断链。
                lastAlignedURL = url
                var aligned = navigationAction.request
                aligned.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
                decisionHandler(.cancel)
                webView.load(aligned)
                return
            }
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }
            decisionHandler(.allow)
        }

        func attach(to webView: WKWebView) {
            attachedWebView = webView
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in
                    guard let self, self.attachedWebView === webView else { return }
                    self.state.progress = webView.estimatedProgress
                    self.state.isLoading = webView.estimatedProgress < 1
                }
            }
        }

        func detach() {
            progressObservation?.invalidate()
            progressObservation = nil
            if let wv = attachedWebView, state.webView === wv {
                Task { @MainActor [state, weak wv] in
                    if state.webView === wv {
                        state.webView = nil
                    }
                }
            }
            attachedWebView = nil
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "kairoDiag",
                  let msgWebView = message.webView,
                  attachedWebView === msgWebView,
                  let dict = message.body as? [String: Any] else { return }
            let transport = dict["transport"] as? String ?? "unknown"
            let phase = dict["phase"] as? String ?? "unknown"
            let durationMs = dict["durationMs"] as? Int ?? 0
            let statusCode = dict["statusCode"] as? Int ?? 0
            let ok = dict["ok"] as? Bool ?? false
            let spaceID = space.id
            Task { @MainActor in
                // ws_open 仅代表 101 握手建立，不等同于 AI 回复成功；仅在收到真实响应头或流数据后标记 chatTransportReady。
                if ok && (phase == "fetch_headers" || phase == "sse_headers" || phase == "sse_first_chunk" || phase == "sse_end" || phase == "xhr_end") {
                    state.readyStages.chatTransportReady = true
                }
                SwitchDiagnostics.shared.recordChatTransportMetadata(
                    spaceID: spaceID,
                    transport: transport,
                    phase: phase,
                    durationMs: durationMs,
                    statusCode: statusCode,
                    ok: ok
                )
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in state.isLoading = true }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let finishedURL = webView.url?.absoluteString ?? ""
            let currentURL = webView.url
            Task { @MainActor in
                state.isLoading = false
                state.progress = 1
                state.readyStages.pageReady = true
                if let url = currentURL { state.urlString = url.absoluteString }
                state.canGoBack = webView.canGoBack
                state.canGoForward = webView.canGoForward
                SwitchDiagnostics.shared.markPageLoadFinished(spaceID: space.id, sanitizedURL: finishedURL)
            }
            if let currentURL,
               let host = currentURL.host?.lowercased(),
               !TrackingParams.isAuthNavigation(currentURL),
               (space.ai.chatHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) ||
                (space.customHost.map { host == $0 || host.hasSuffix("." + $0) } ?? false)) {
                detectAccountEmail(in: webView)
                if space.avatarImageData == nil {
                    detectAccountAvatar(in: webView)
                }
            }
        }

        private func detectAccountAvatar(in webView: WKWebView) {
            let spaceID = space.id
            let proxy = space.proxy
            guard space.proxyEnabled, proxy.kind != .none else { return }
            let js = """
            (function(){
              try {
                var imgs = document.querySelectorAll('img[alt*="avatar" i], img[alt*="profile" i], header img, nav img, button[aria-haspopup="menu"] img');
                for (var i = 0; i < imgs.length; i++) {
                  var img = imgs[i];
                  var r = img.getBoundingClientRect();
                  if (r.width >= 20 && r.width <= 128 && r.height >= 20 && r.height <= 128) {
                    var src = (img.currentSrc || img.src || '').trim();
                    if (src.indexOf('https://') === 0 || src.indexOf('data:image/') === 0) return src;
                  }
                }
              } catch(_) {}
              return '';
            })();
            """
            webView.evaluateJavaScript(js) { value, _ in
                guard let raw = value as? String, !raw.isEmpty else { return }
                if raw.hasPrefix("data:image/") {
                    guard let comma = raw.firstIndex(of: ",") else { return }
                    let b64 = String(raw[raw.index(after: comma)...])
                    if let data = Data(base64Encoded: b64) {
                        SpaceAvatarCache.saveIfChanged(data, for: spaceID)
                    }
                    return
                }
                guard let url = URL(string: raw),
                      url.scheme?.lowercased() == "https",
                      let configs = try? ProxyManager.proxyConfigurations(for: proxy),
                      !configs.isEmpty else { return }
                Task.detached(priority: .utility) {
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.proxyConfigurations = configs
                    cfg.waitsForConnectivity = false
                    cfg.timeoutIntervalForRequest = 6
                    cfg.timeoutIntervalForResource = 8
                    let session = URLSession(configuration: cfg)
                    defer { session.invalidateAndCancel() }
                    guard let (data, resp) = try? await session.data(from: url),
                          let http = resp as? HTTPURLResponse,
                          (200...299).contains(http.statusCode),
                          data.count <= SpaceAvatarCache.maxBytes else { return }
                    SpaceAvatarCache.saveIfChanged(data, for: spaceID)
                }
            }
        }

        private func detectAccountEmail(in webView: WKWebView) {
            let js = """
            (function(){
              try {
                var re = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/;
                var selectors = ['[data-testid*="email"]','[data-testid*="profile"]','[aria-label*="@"]','button[aria-haspopup="menu"]'];
                for (var i = 0; i < selectors.length; i++) {
                  var els = document.querySelectorAll(selectors[i]);
                  for (var j = 0; j < els.length; j++) {
                    var txt = (els[j].getAttribute('aria-label') || els[j].innerText || '').trim();
                    var m = txt.match(re);
                    if (m) return m[0];
                  }
                }
              } catch(_) {}
              return '';
            })();
            """
            webView.evaluateJavaScript(js) { [weak self] value, _ in
                guard let self, let email = value as? String, !email.isEmpty else { return }
                Task { @MainActor in
                    self.onAccountDetected?(email)
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame,
               let http = navigationResponse.response as? HTTPURLResponse {
                let code = http.statusCode
                Task { @MainActor in
                    if code == 403 || code >= 500 {
                        state.sessionIssue = "页面返回 HTTP \(code)，可能遇到风控拦截或会话异常"
                    } else {
                        state.sessionIssue = nil
                    }
                }
            }
            if navigationResponse.isForMainFrame {
                if !navigationResponse.canShowMIMEType {
                    decisionHandler(.download)
                    return
                }
                if let http = navigationResponse.response as? HTTPURLResponse,
                   let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
                   disp.contains("attachment") {
                    decisionHandler(.download)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        private var activeDownloads: [ObjectIdentifier: URL] = [:]

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
            let rawName = suggestedFilename.isEmpty ? "download" : suggestedFilename
            let safeName = rawName
                .replacingOccurrences(of: "\\", with: "_")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
                .replacingOccurrences(of: "\0", with: "_")
                .replacingOccurrences(of: "..", with: "_")
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("KairoDownloads", isDirectory: true).appendingPathComponent(String(space.id.uuidString.prefix(8)), isDirectory: true)
            // 清理超过 1 小时的历史下载临时文件，避免敏感导出文件长期滞留沙盒 tmp
            if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                let cutoff = Date().addingTimeInterval(-3600)
                for item in existing {
                    let mod = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    if mod < cutoff { try? FileManager.default.removeItem(at: item) }
                }
            }
            do {
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.complete]
                )
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: dir.path
                )
                try SecureFileStore.protectTransientFile(dir)
            } catch {
                Task { @MainActor in state.sessionIssue = "下载目录无法启用文件保护，已取消下载。" }
                return nil
            }
            let dest = dir.appendingPathComponent("\(UUID().uuidString.prefix(6))-\(safeName)")
            activeDownloads[ObjectIdentifier(download)] = dest
            return dest
        }

        func downloadDidFinish(_ download: WKDownload) {
            let key = ObjectIdentifier(download)
            guard let fileURL = activeDownloads.removeValue(forKey: key) else { return }
            try? SecureFileStore.protectTransientFile(fileURL)
            Task { @MainActor in
                presentShareSheet(for: fileURL)
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            activeDownloads.removeValue(forKey: ObjectIdentifier(download))
            Task { @MainActor in
                state.sessionIssue = "文件下载失败：\(error.localizedDescription)"
            }
        }

        @MainActor
        private func presentShareSheet(for fileURL: URL) {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
            while let presented = top.presentedViewController { top = presented }
            let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
            if let pop = activity.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            }
            top.present(activity, animated: true)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // 后台内存回收导致 WebContent 进程被杀时，先确认代理/内核存活再重载，避免白屏或报错。
            if let onProcessTerminate {
                Task { @MainActor in onProcessTerminate() }
            } else {
                webView.reload()
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.code == NSURLErrorCancelled { return }
            Task { @MainActor in
                state.isLoading = false
                state.sessionIssue = "页面加载失败：\(error.localizedDescription)"
                SwitchDiagnostics.shared.recordError(spaceID: space.id, category: "provisional_nav", code: nsErr.code, summary: error.localizedDescription)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.code == NSURLErrorCancelled { return }
            Task { @MainActor in
                state.isLoading = false
                state.sessionIssue = "页面加载中断：\(error.localizedDescription)"
                SwitchDiagnostics.shared.recordError(spaceID: space.id, category: "navigation_fail", code: nsErr.code, summary: error.localizedDescription)
            }
        }
    }
}
