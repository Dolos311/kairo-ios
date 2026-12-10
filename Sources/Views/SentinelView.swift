import SwiftUI
import WebKit
import UniformTypeIdentifiers

/// Kairo Sentinel 本地安全中心主界面（由 Settings -> 安全中心 进入，纯本地实时检测）。
struct SentinelView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var lockController: AppLockController
    @EnvironmentObject private var browserState: BrowserState
    @StateObject private var sentinel = SentinelCenter.shared

    @AppStorage("faceIDLock") private var faceIDLock = false
    @AppStorage("httpsOnly") private var httpsOnly = true
    @State private var blockerEnabled = ContentBlocker.isEnabled
    @State private var statusBanner: String?
    @State private var reportCopiedBanner: String?
    @State private var expandInfra = false
    @State private var expandSpaces = true
    @State private var expandEvents = false
    @State private var expandProtection = false
    @State private var expandBoundary = false
    @State private var expandRegions = false
    @State private var regionRefreshToken = 0

    var body: some View {
        List {
            // 1. 全局安全状态总览
            Section("全局安全状态") {
                if let snapshot = sentinel.latestSnapshot {
                    HStack(spacing: 12) {
                        statusBadge(snapshot.overallStatus)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("综合状态：\(snapshot.overallStatus.rawValue)")
                                .font(.headline)
                            Text("检测时间：\(snapshot.checkedAt.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if sentinel.isAuditing {
                            ProgressView().controlSize(.small)
                        }
                    }

                    if snapshot.overallStatus == .unknown {
                        Text("核心、本地端口与存储均正常；由于 iOS 公开 API 不支持回读 WebKit 底层代理目标，状态显示「无法检测」属正常限制，不代表代理失效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        Button {
                            Task {
                                await sentinel.runLocalAudit(store: store, subscriptionStore: subscriptionStore)
                            }
                        } label: {
                            Label("重新检测", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .disabled(sentinel.isAuditing)

                        Menu {
                            Button {
                                let report = sentinel.exportSanitizedReport(snapshot: snapshot)
                                UIPasteboard.general.setItems(
                                    [[UTType.utf8PlainText.identifier: report]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                                )
                                reportCopiedBanner = "已复制纯本地安全报告（仅限本机剪贴板，2 分钟后自动清除）"
                            } label: {
                                Label("复制本地安全报告", systemImage: "doc.on.doc")
                            }

                            Button {
                                let log = RuntimeAuditLog.shared.exportReport(
                                    store: store,
                                    subscriptionStore: subscriptionStore,
                                    lockController: lockController,
                                    browserState: browserState
                                )
                                UIPasteboard.general.setItems(
                                    [[UTType.utf8PlainText.identifier: log]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                                )
                                reportCopiedBanner = "已复制启动与运行参数自检日志（仅限本机剪贴板，2 分钟后自动清除）"
                            } label: {
                                Label("复制启动与运行参数日志", systemImage: "list.bullet.rectangle")
                            }
                        } label: {
                            Label("导出报告", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在执行本地安全检测…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                if let reportCopiedBanner {
                    Text(reportCopiedBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // 2. 分组折叠的实时检测详情
            if let snapshot = sentinel.latestSnapshot {
                Section("实时安全检测") {
                    DisclosureGroup(isExpanded: $expandInfra) {
                        ForEach([snapshot.storageCheck, snapshot.coreCheck, snapshot.externalVPNCheck]) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.title).font(.subheadline.weight(.medium))
                                    Spacer()
                                    statusTag(item.status)
                                }
                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    } label: {
                        HStack {
                            Text("基础设施检测（3 项）")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            let infraWorst = worstStatus([snapshot.storageCheck.status, snapshot.coreCheck.status, snapshot.externalVPNCheck.status])
                            statusTag(infraWorst)
                        }
                    }

                    DisclosureGroup(isExpanded: $expandSpaces) {
                        if snapshot.spaceSummaries.isEmpty {
                            Text("暂无 Space")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(snapshot.spaceSummaries) { summary in
                                NavigationLink {
                                    SentinelSpaceDetailView(summary: summary)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(summary.emoji)
                                            .font(.title3)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(summary.name)
                                                    .font(.subheadline.weight(.medium))
                                                if summary.isActive {
                                                    Text("当前")
                                                        .font(.caption2)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.accentColor.opacity(0.15))
                                                        .clipShape(Capsule())
                                                }
                                            }
                                            Text("\(summary.aiLabel) · \(summary.proxyKindLabel) · \(summary.coherenceDetail)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        statusTag(summary.overallStatus)
                                    }
                                }
                            }
                        }
                    } label: {
                        Text("Space 实时健康（\(snapshot.spaceSummaries.count)）")
                            .font(.subheadline.weight(.medium))
                    }

                    DisclosureGroup(isExpanded: $expandEvents) {
                        if snapshot.recentEvents.isEmpty {
                            Text("近期未记录异常或告警事件")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(snapshot.recentEvents.prefix(12)) { event in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text("\(event.spaceName) · \(event.category)")
                                            .font(.caption.weight(.semibold))
                                        Spacer()
                                        statusTag(event.severity)
                                    }
                                    Text(event.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    } label: {
                        HStack {
                            Text("近期事件记录（\(snapshot.recentEvents.count)）")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            if snapshot.recentEvents.isEmpty {
                                Text("无异常")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            // 3. 折叠的安全防护策略
            Section("防护策略与工具") {
                DisclosureGroup("访问保护与防追踪设置", isExpanded: $expandProtection) {
                    Toggle("面容 ID / 设备密码锁定", isOn: Binding(
                        get: { faceIDLock },
                        set: { enabled in
                            if enabled {
                                let cap = lockController.capabilityStatus()
                                guard cap.biometryAvailable || cap.devicePasscodeAvailable else {
                                    faceIDLock = false
                                    statusBanner = "当前设备未启用面容 ID 或设备密码，无法开启应用锁。"
                                    return
                                }
                                faceIDLock = true
                                lockController.syncLockPreference(true)
                                Task {
                                    let res = await lockController.verifyIdentityNow(reason: "验证身份以开启 Kairo 应用锁")
                                    if !res.success {
                                        faceIDLock = false
                                        lockController.syncLockPreference(false)
                                        statusBanner = res.message ?? "身份验证未通过，未开启应用锁。"
                                    } else {
                                        statusBanner = "已开启应用锁（\(cap.detail)）"
                                    }
                                }
                            } else {
                                faceIDLock = false
                                lockController.syncLockPreference(false)
                                statusBanner = "已关闭应用锁"
                            }
                        }
                    ))
                    Toggle("强制防 HTTP 降级与子资源升级", isOn: $httpsOnly)
                    Toggle("启用轻量追踪器拦截（默认关闭）", isOn: $blockerEnabled)
                        .onChange(of: blockerEnabled) { _, newValue in
                            ContentBlocker.isEnabled = newValue
                            Task {
                                await ContentBlocker.prepare()
                                statusBanner = newValue
                                    ? "内容拦截已开启（\(ContentBlocker.activeRuleCount) 条规则，已自动排除 AI/登录域）"
                                    : "内容拦截已关闭"
                            }
                        }
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                DisclosureGroup("地区合规与动态放行（永久拦截 CN）", isExpanded: $expandRegions) {
                    Text("CN（中国大陆）永久锁定拦截；HK（中国香港）已默认放行。如 AI 厂商后续开放其他地区，可在此直接切换，无需更新 App。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(["MO", "RU", "BY", "IR", "KP", "SY", "CU"], id: \.self) { code in
                        Toggle(
                            "\(code) · \(AIRegionPolicy.displayName(for: code))",
                            isOn: Binding(
                                get: {
                                    _ = regionRefreshToken
                                    return AIRegionPolicy.customAllowedCountries.contains(code)
                                },
                                set: { allowed in
                                    AIRegionPolicy.setCustomAllowed(code, allowed: allowed)
                                    regionRefreshToken &+= 1
                                }
                            )
                        )
                    }
                }

                NavigationLink {
                    DiagnosticsBackupView()
                } label: {
                    Label("诊断日志与空间配置备份", systemImage: "stethoscope")
                }

                DisclosureGroup("隔离与检测边界说明", isExpanded: $expandBoundary) {
                    Text("Sentinel 全部检测均在本地执行：无代理或 IP 校验不通过时默认强制断网（绝不直连）；代理节点默认严格校验证书；无法检测的项目明确标注为「无法检测」。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("应用锁采用 Fail-Closed 策略：后台切回自动重新锁定。HTTPS 升级覆盖主框架与 fetch/XHR/WebSocket/sendBeacon 子资源。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("安全中心（Sentinel）")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await sentinel.runLocalAudit(store: store, subscriptionStore: subscriptionStore)
            if let snap = sentinel.latestSnapshot {
                let infraWorst = worstStatus([snap.storageCheck.status, snap.coreCheck.status, snap.externalVPNCheck.status])
                if infraWorst == .error || infraWorst == .warning {
                    expandInfra = true
                }
            }
        }
    }

    private func worstStatus(_ statuses: [SentinelCenter.CheckStatus]) -> SentinelCenter.CheckStatus {
        if statuses.contains(.error) { return .error }
        if statuses.contains(.warning) { return .warning }
        if statuses.contains(.unknown) { return .unknown }
        return .healthy
    }

    @ViewBuilder
    private func statusBadge(_ status: SentinelCenter.CheckStatus) -> some View {
        let (icon, color): (String, Color) = {
            switch status {
            case .healthy: return ("checkmark.shield.fill", .green)
            case .warning: return ("exclamationmark.shield.fill", .orange)
            case .error: return ("xmark.shield.fill", .red)
            case .unknown: return ("questionmark.circle.fill", .gray)
            }
        }()
        Image(systemName: icon)
            .font(.title2)
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func statusTag(_ status: SentinelCenter.CheckStatus) -> some View {
        let color: Color = {
            switch status {
            case .healthy: return .green
            case .warning: return .orange
            case .error: return .red
            case .unknown: return .gray
            }
        }()
        Text(status.rawValue)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(color)
            .background(color.opacity(0.14))
            .clipShape(Capsule())
    }
}

/// 单个 Space 的详细本地安全诊断页。
struct SentinelSpaceDetailView: View {
    let summary: SentinelCenter.SpaceHealthSummary
    @EnvironmentObject private var store: SpaceStore
    @State private var layeredReport: ProxyManager.LayeredProxyHealthReport?
    @State private var isProbing = false

    var body: some View {
        List {
            Section("Space 概览") {
                LabeledContent("空间", value: "\(summary.emoji) \(summary.name)")
                LabeledContent("AI 环境", value: summary.aiLabel)
                LabeledContent("代理模式", value: summary.proxyEnabled ? summary.proxyKindLabel : "已关闭（离线）")
                LabeledContent("综合状态", value: summary.overallStatus.rawValue)
                if let ip = summary.pinnedExitIP {
                    LabeledContent("锚定出口 IP", value: ip)
                }
                if let cc = summary.pinnedExitCountry {
                    LabeledContent("锚定国家/地区", value: cc)
                }
            }

            Section {
                detailRow(
                    title: "WebKit 数据仓库绑定（\(summary.webKitBindingLabel)）",
                    status: summary.webKitBoundStatus,
                    detail: summary.webKitBoundDetail
                )
                detailRow(title: "本地内核状态", status: summary.coreStatus, detail: summary.coreDetail)
                detailRow(title: "端口可达性", status: summary.portStatus, detail: summary.portDetail)
                detailRow(title: "地区与指纹一致性", status: summary.coherenceStatus, detail: summary.coherenceDetail)
            } header: {
                Text("静态与运行时检查")
            } footer: {
                Text("“已配置（系统 API 无法确认）”表示代理配置已存在且已禁用 Failover，仅因 iOS 公开 API 不暴露协议类型、地址与端口而无法深度核对，不代表代理失效，也不代表已完成完整校验。")
            }

            Section("实时分层探测") {
                Button {
                    Task { await runLayeredProbe() }
                } label: {
                    if isProbing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在探测节点与出口…")
                        }
                    } else {
                        Label("运行实时分层探测", systemImage: "waveform.path.ecg")
                    }
                }
                .disabled(isProbing)

                if let report = layeredReport {
                    layeredRow(title: "内核运行", item: report.coreRunning)
                    layeredRow(title: "本地端口", item: report.localPortReachable)
                    layeredRow(title: "节点连通", item: report.nodeReachable)
                    layeredRow(title: "出口核验", item: report.exitUsable)
                    layeredRow(title: "WebKit 绑定", item: report.webKitBound)
                    layeredRow(title: "网络变化", item: report.networkChanged)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外部 VPN 检测：\(report.externalVPN.state.rawValue)")
                            .font(.subheadline.weight(.medium))
                        Text(report.externalVPN.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle(summary.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func runLayeredProbe() async {
        guard let space = store.spaces.first(where: { $0.id == summary.id }) else { return }
        isProbing = true
        defer { isProbing = false }
        let snap = CoreManager.shared.activeSnapshot()
        let coreAlive = (space.proxy.kind != .local) || (snap.state == .running && snap.ownerID == space.id)
        let dataStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        layeredReport = await ProxyManager.diagnoseLayeredHealth(
            for: space,
            dataStore: dataStore,
            coreAlive: coreAlive,
            coreError: CoreManager.shared.lastError,
            networkChanged: CoreManager.shared.networkChangedSinceVerification
        )
    }

    @ViewBuilder
    private func detailRow(title: String, status: SentinelCenter.CheckStatus, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text(status.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(status == .healthy ? .green : (status == .error ? .red : (status == .warning ? .orange : .gray)))
            }
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func layeredRow(title: String, item: ProxyManager.HealthCheckItemResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text(item.status.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(item.status == .healthy ? .green : (item.status == .error ? .red : (item.status == .warning ? .orange : .gray)))
            }
            Text(item.detail).font(.caption).foregroundStyle(.secondary)
            if let reason = item.reason {
                Text(reason).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}
