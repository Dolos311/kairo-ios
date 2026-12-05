import SwiftUI
import WebKit

/// 重新设计的空间「IP 纯净度、节点与 VPN 控制」中心：
/// - 顶部卡片：头像 + 空间名 + AI 标签 + 显眼「编辑」按钮；
/// - 核心区：VPN 开关 + 纯净度评分胶囊 + 出口 IP / 地区 / 运营商 / 粘性校验；
/// - 次级折叠区（默认全不展开）：切换代理节点（支持长按测速）、多源明细与本地指纹自检。
struct SecurityCheckView: View {
    let space: Space
    var onEditSpace: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore
    @EnvironmentObject private var browserState: BrowserState
    @EnvironmentObject private var lockController: AppLockController
    @AppStorage("faceIDLock") private var faceIDLock = false

    @State private var loading = true
    @State private var switchingNode = false
    @State private var recoveringProxy = false
    @State private var switchError: String?
    @State private var report: ProxyManager.IPPurityReport?
    @State private var layeredHealth: ProxyManager.LayeredProxyHealthReport?
    @State private var vpnReport: ProxyManager.ExternalVPNReport = ProxyManager.detectExternalVPN()
    @State private var authStatus: AuthCapabilityStatus?
    @State private var lastCheckedAt: Date?
    @State private var runtimeSelfCheck: String?

    // 所有次级区默认不展开
    @State private var showNodeSwitcher = false
    @State private var expandedSubIDs: Set<UUID> = []
    @State private var showFindings = false
    @State private var showIsolation = false

    private var currentSpace: Space {
        store.spaces.first(where: { $0.id == space.id }) ?? space
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    heroCard
                    purityAndVPNCard
                    diagnosticsEntryCard
                    secondarySection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("空间安全与网络")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        Task { await runCheck() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading || switchingNode || recoveringProxy)
                    .accessibilityLabel("重新检测")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await runCheck()
            }
        }
    }

    // MARK: - 顶部空间卡片（含直接编辑入口）

    private var heroCard: some View {
        HStack(spacing: 14) {
            SpaceAvatarView(space: currentSpace, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(currentSpace.name)
                    .font(.headline)
                HStack(spacing: 6) {
                    Text(currentSpace.ai.label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    if currentSpace.proxyEnabled {
                        let realCC = currentSpace.pinnedExitCountry ?? currentSpace.proxy.country
                        let realName = realCC.flatMap { Locale(identifier: "zh_CN").localizedString(forRegionCode: $0) } ?? (currentSpace.proxy.nodeLabel ?? "已连接")
                        Text("\(flagEmoji(for: realCC)) \(realName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("未连代理")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if let onEditSpace {
                Button {
                    dismiss()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        onEditSpace()
                    }
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 核心 IP 纯净度 + VPN 开关卡片

    private var purityAndVPNCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("空间代理 (VPN)", systemImage: currentSpace.proxyEnabled ? "checkmark.shield.fill" : "shield.slash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(currentSpace.proxyEnabled ? .primary : .secondary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { currentSpace.proxyEnabled },
                    set: { enabled in
                        store.setProxyEnabled(enabled, for: currentSpace)
                        if enabled {
                            Task { await runCheck() }
                        } else {
                            report = nil
                            loading = false
                        }
                    }
                ))
                .labelsHidden()
                .disabled(currentSpace.proxy.kind == .none && !currentSpace.proxyEnabled)
            }

            Divider()

            if currentSpace.proxy.kind == .none {
                Text("当前空间尚未绑定节点，请展开下方「切换代理节点」选择一个节点。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !currentSpace.proxyEnabled {
                Label("VPN 已关闭，当前空间保持离线（绝不直连）", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if loading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在聚合检测 4 个 IP 源与风险评分…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if let report {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("IP 纯净度评估")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(report.riskLevelText)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(scoreColor(for: report))
                    }
                    Spacer()
                    Text("\(report.purityScore)")
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .foregroundStyle(scoreColor(for: report))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(scoreColor(for: report).opacity(0.14), in: Capsule())
                }

                VStack(spacing: 8) {
                    metricRow(title: "出口 IP", value: report.exitIP ?? "未知")
                    metricRow(title: "归属地", value: {
                        let flag = flagEmoji(for: report.countryCode)
                        let parts = [report.countryCode, report.city].compactMap { $0 }.joined(separator: " · ")
                        return parts.isEmpty ? "未知" : (flag.isEmpty ? parts : "\(flag) \(parts)")
                    }())
                    if let org = report.asnOrg {
                        metricRow(title: "运营商 / ASN", value: org)
                    }
                    if let pinned = currentSpace.pinnedExitIP, let current = report.exitIP {
                        HStack {
                            Text("粘性 IP")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(pinned == current ? "✓ 一致（未漂移）" : "已漂移（原 \(pinned)）")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(pinned == current ? .green : .orange)
                        }
                    }
                }

                if vpnReport.state == .suspected {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(vpnReport.summary)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }

                if let blocked = report.blockedReason {
                    Label(blocked, systemImage: "xmark.shield.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                } else if !report.riskWarnings.isEmpty {
                    Label("风险提示：\(report.riskWarnings.joined(separator: " / "))", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                }
            }

            if let switchError {
                Text(switchError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 独立安全体检入口（点击进入专属诊断页，避免主面板拥挤）

    private var diagnosticsEntryCard: some View {
        NavigationLink {
            ScrollView {
                diagnosticsDetailList
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("7 项安全与网络体检")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await runCheck() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading || switchingNode || recoveringProxy)
                }
            }
        } label: {
            HStack(spacing: 12) {
                Label("安全与网络体检（7 项）", systemImage: "checklist")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text(diagnosticsSummaryBadge)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(diagnosticsSummaryColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(diagnosticsSummaryColor)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var diagnosticsSummaryBadge: String {
        if loading { return "检测中…" }
        let statuses: [ProxyManager.HealthItemStatus] = [
            authItemStatus,
            vpnItemStatus,
            layeredHealth?.coreRunning.status ?? .unknown,
            layeredHealth?.nodeReachable.status ?? .unknown,
            layeredHealth?.exitUsable.status ?? .unknown,
            layeredHealth?.webKitBound.status ?? .unknown,
            spaceConfigStatus
        ]
        let errorCount = statuses.filter { $0 == .error }.count
        if errorCount > 0 { return "\(errorCount) 项异常" }
        let warnCount = statuses.filter { $0 == .warning || $0 == .unknown }.count
        if warnCount > 0 { return "\(warnCount) 项提示" }
        return "全部正常"
    }

    private var diagnosticsSummaryColor: Color {
        if loading { return .secondary }
        let badge = diagnosticsSummaryBadge
        if badge.contains("异常") { return .red }
        if badge.contains("提示") { return .orange }
        return .green
    }

    private var diagnosticsDetailList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("分项安全与网络诊断", systemImage: "checklist")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let lastCheckedAt {
                    Text(Self.timeFormatter.string(from: lastCheckedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            // 1. Face ID / 设备认证状态
            diagnosticRow(
                title: "1. Face ID / 设备认证",
                status: authItemStatus,
                detail: authItemDetail,
                reason: authStatus?.biometryAvailable == false ? "将仅在不可用/未录入/锁定时回退设备密码" : nil,
                timestamp: lastCheckedAt
            ) {
                if !faceIDLock {
                    Button("开启应用锁") {
                        faceIDLock = true
                        lockController.syncLockPreference(true)
                        Task { await runCheck() }
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Button("测试 Face ID") {
                        Task {
                            let res = await lockController.verifyIdentityNow()
                            if !res.success {
                                switchError = res.message ?? "Face ID 验证未通过"
                            }
                            await runCheck()
                        }
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            Divider()

            // 2. 外部系统 VPN 检测
            diagnosticRow(
                title: "2. 外部系统 VPN 检测",
                status: vpnItemStatus,
                detail: vpnReport.state.rawValue,
                reason: vpnReport.evidence.isEmpty ? vpnReport.limitations.first : vpnReport.evidence.joined(separator: "；"),
                timestamp: vpnReport.checkedAt
            ) {
                Button("重新检测") {
                    vpnReport = ProxyManager.detectExternalVPN()
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            if vpnReport.state == .suspected || vpnReport.state == .unknown {
                Text(vpnReport.limitations.joined(separator: " "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // 3. 本地 Core 状态
            diagnosticRow(
                title: "3. 本地 Core 状态",
                status: layeredHealth?.coreRunning.status ?? (loading ? .unknown : .warning),
                detail: layeredHealth?.coreRunning.detail ?? (loading ? "正在检查…" : "等待检测"),
                reason: layeredHealth?.coreRunning.reason,
                timestamp: layeredHealth?.coreRunning.checkedAt
            ) {
                if currentSpace.proxy.kind != .none && (layeredHealth?.coreRunning.status == .error || layeredHealth?.localPortReachable.status == .error) {
                    recoveryActionButton(title: "恢复代理")
                }
            }

            Divider()

            // 4. 代理节点连接状态
            diagnosticRow(
                title: "4. 代理节点连接",
                status: layeredHealth?.nodeReachable.status ?? (loading ? .unknown : .warning),
                detail: layeredHealth?.nodeReachable.detail ?? (loading ? "正在探测…" : "等待检测"),
                reason: layeredHealth?.nodeReachable.reason,
                timestamp: layeredHealth?.nodeReachable.checkedAt
            ) {
                if layeredHealth?.nodeReachable.status == .error {
                    Button("切换节点") {
                        showNodeSwitcher = true
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            Divider()

            // 5. 代理出口状态
            diagnosticRow(
                title: "5. 代理出口状态",
                status: layeredHealth?.exitUsable.status ?? (loading ? .unknown : .warning),
                detail: layeredHealth?.exitUsable.detail ?? (loading ? "正在校验…" : "等待检测"),
                reason: layeredHealth?.exitUsable.reason,
                timestamp: layeredHealth?.exitUsable.checkedAt
            ) {
                EmptyView()
            }

            Divider()

            // 6. WebKit 代理绑定状态
            diagnosticRow(
                title: "6. WebKit 代理绑定",
                status: layeredHealth?.webKitBound.status ?? (loading ? .unknown : .warning),
                detail: layeredHealth?.webKitBound.detail ?? (loading ? "正在检查…" : "等待检测"),
                reason: layeredHealth?.webKitBound.reason,
                timestamp: layeredHealth?.webKitBound.checkedAt
            ) {
                if currentSpace.proxy.kind != .none && layeredHealth?.webKitBound.status != .healthy {
                    recoveryActionButton(title: "重新绑定")
                }
            }

            Divider()

            // 7. 当前空间配置状态
            diagnosticRow(
                title: "7. 当前空间配置",
                status: spaceConfigStatus,
                detail: spaceConfigDetail,
                reason: spaceConfigReason,
                timestamp: lastCheckedAt
            ) {
                if currentSpace.proxy.kind != .none && (!currentSpace.proxyEnabled || CoreManager.shared.networkChangedSinceVerification) {
                    recoveryActionButton(title: currentSpace.proxyEnabled ? "重新验证" : "打开代理")
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private func recoveryActionButton(title: String) -> some View {
        Button {
            Task { await runRecovery() }
        } label: {
            if recoveringProxy {
                ProgressView().controlSize(.mini)
            } else {
                Text(title)
            }
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.borderedProminent)
        .controlSize(.mini)
        .disabled(recoveringProxy || switchingNode)
    }

    private func diagnosticRow<Action: View>(
        title: String,
        status: ProxyManager.HealthItemStatus,
        detail: String,
        reason: String?,
        timestamp: Date?,
        @ViewBuilder action: () -> Action
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.footnote.weight(.semibold))
                Spacer()
                Text(status.rawValue)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(statusColor(status).opacity(0.14), in: Capsule())
                    .foregroundStyle(statusColor(status))
                action()
            }
            HStack {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let timestamp {
                    Text(Self.timeFormatter.string(from: timestamp))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            if let reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(status == .error ? .red : .secondary)
            }
        }
    }

    private var authItemStatus: ProxyManager.HealthItemStatus {
        guard let authStatus else { return .unknown }
        if !authStatus.biometryAvailable && !authStatus.devicePasscodeAvailable { return .error }
        if !faceIDLock { return .warning }
        return authStatus.biometryAvailable ? .healthy : .warning
    }

    private var authItemDetail: String {
        let lockState = faceIDLock ? "应用锁已开启" : "应用锁未开启"
        guard let authStatus else { return "\(lockState) · 正在检测认证能力" }
        return "\(lockState) · \(authStatus.detail)"
    }

    private var vpnItemStatus: ProxyManager.HealthItemStatus {
        switch vpnReport.state {
        case .notDetected: return .healthy
        case .suspected: return .warning
        case .unknown: return .unknown
        }
    }

    private var spaceConfigStatus: ProxyManager.HealthItemStatus {
        if currentSpace.proxy.kind == .none || !currentSpace.proxyEnabled { return .error }
        if let cc = currentSpace.pinnedExitCountry, !currentSpace.fingerprint.isCoherent(with: cc) { return .error }
        if CoreManager.shared.networkChangedSinceVerification { return .warning }
        return .healthy
    }

    private var spaceConfigDetail: String {
        if currentSpace.proxy.kind == .none { return "尚未绑定节点" }
        if !currentSpace.proxyEnabled { return "代理开关已关闭（保持离线）" }
        let label = currentSpace.proxy.nodeLabel ?? currentSpace.proxy.host ?? "已配置"
        return "节点：\(label) · 指纹：\(currentSpace.fingerprint.timeZoneID)"
    }

    private var spaceConfigReason: String? {
        if let cc = currentSpace.pinnedExitCountry, !currentSpace.fingerprint.isCoherent(with: cc) {
            return "出口地区 \(cc) 与指纹时区不匹配"
        }
        if CoreManager.shared.networkChangedSinceVerification {
            return "检测到网络切换，建议重新验证"
        }
        return nil
    }

    private func statusColor(_ status: ProxyManager.HealthItemStatus) -> Color {
        switch status {
        case .healthy: return .green
        case .warning: return .orange
        case .error: return .red
        case .unknown: return .secondary
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: - 默认折叠的次级区（切换节点支持长按测速、明细、自检）

    private var secondarySection: some View {
        VStack(spacing: 12) {
            DisclosureGroup(isExpanded: $showNodeSwitcher) {
                VStack(alignment: .leading, spacing: 8) {
                    if subscriptionStore.subscriptions.isEmpty {
                        Text("暂无订阅，请前往「设置 → 代理订阅」导入。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    } else {
                        ForEach(subscriptionStore.subscriptions) { sub in
                            let aiNodes = sub.nodes.filter {
                                $0.country.map { AIRegionPolicy.isSupported(countryCode: $0) } ?? true
                            }
                            if !aiNodes.isEmpty {
                                DisclosureGroup(isExpanded: Binding(
                                    get: { expandedSubIDs.contains(sub.id) },
                                    set: { open in
                                        if open { expandedSubIDs.insert(sub.id) }
                                        else { expandedSubIDs.remove(sub.id) }
                                    }
                                )) {
                                    VStack(spacing: 6) {
                                        ForEach(aiNodes) { node in
                                            nodeRow(node: node, subscriptionID: sub.id)
                                        }
                                    }
                                    .padding(.top, 6)
                                } label: {
                                    HStack {
                                        Text(sub.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(aiNodes.count) 个节点")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                Label("切换代理节点", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.medium))
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            if let report, !report.findings.isEmpty {
                DisclosureGroup(isExpanded: $showFindings) {
                    VStack(spacing: 10) {
                        ForEach(report.findings) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(item.sourceName).font(.subheadline.weight(.semibold))
                                    if let ms = item.latencyMs {
                                        Text("\(ms) ms")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(flagEmoji(for: item.countryCode)) \(item.countryCode ?? "--")")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(AIRegionPolicy.isSupported(countryCode: item.countryCode) ? Color.green.opacity(0.15) : Color.red.opacity(0.2), in: Capsule())
                                }
                                Text("出口 IP：\(item.ip ?? "未知")\(item.city.map { " · 城市：\($0)" } ?? "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let org = item.asnOrg {
                                    Text("运营商 / ASN：\(org)\(item.asnType.map { "（\($0.uppercased())）" } ?? "")")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                HStack(spacing: 10) {
                                    Label(item.isTor ? "Tor 匿名出口" : "非 Tor", systemImage: item.isTor ? "xmark.circle.fill" : "checkmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(item.isTor ? .red : .green)
                                    Label(item.isProxyOrHosting ? "代理 / 机房库标记" : "未命中代理标记", systemImage: item.isProxyOrHosting ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(item.isProxyOrHosting ? .orange : .green)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if item.id != report.findings.last?.id { Divider() }
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Label("多源检测明细（\(report.findings.count) 源）", systemImage: "network")
                        .font(.subheadline.weight(.medium))
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }

            DisclosureGroup(isExpanded: $showIsolation) {
                VStack(spacing: 8) {
                    metricRow(title: "数据仓库", value: "独立 UUID (\(currentSpace.dataStoreID.uuidString.prefix(8))…)")
                    metricRow(title: "指纹模式", value: currentSpace.canvasFarbling ? "1-bit 微扰模式" : "零噪点原生模式")
                    metricRow(title: "时区 / 语言", value: "\(currentSpace.fingerprint.timeZoneID) · \(currentSpace.fingerprint.language)")
                    metricRow(title: "泄漏防护", value: "WebRTC / WebAuthn / GPS / EXIF / Referer / Ping")
                    metricRow(title: "底层拦截", value: ContentBlocker.isEnabled ? "已启用（\(ContentBlocker.activeRuleCount) 条）" : "默认关闭（防误伤）")
                    if let host = URL(string: currentSpace.homepageURL)?.host, ContentBlocker.isEnabled {
                        Toggle("当前站点临时放行（\(host)）", isOn: Binding(
                            get: { ContentBlocker.isHostAllowlisted(host) },
                            set: { _ in
                                ContentBlocker.toggleTemporaryBypass(for: host)
                                Task { await ContentBlocker.prepare() }
                            }
                        ))
                        .font(.footnote)
                    }
                    if let last = SwitchDiagnostics.shared.switches.last(where: { $0.toSpaceID == currentSpace.id }) {
                        metricRow(title: "最近切换内核", value: last.coreReused ? "热复用（:\(last.coreListeningPort ?? CoreManager.spacePort)）" : "新启/重载（:\(last.coreListeningPort ?? CoreManager.spacePort)）")
                        if let fetch = last.fetchMetrics {
                            let hdr = fetch.headersDurationMs.map { "响应头 \($0) ms" } ?? "等待响应"
                            let total = fetch.totalDurationMs.map { " · 完成 \($0) ms" } ?? ""
                            metricRow(title: "Fetch 通道", value: "\(hdr)\(total)")
                        }
                        if let sse = last.sseMetrics {
                            let hdr = sse.headersDurationMs.map { "响应头 \($0) ms" } ?? "等待响应"
                            let first = sse.firstChunkMs.map { " · 首块 \($0) ms" } ?? ""
                            let total = sse.totalDurationMs.map { " · 完成 \($0) ms" } ?? ""
                            metricRow(title: "SSE 通道", value: "\(hdr)\(first)\(total)")
                        }
                        if let xhr = last.xhrMetrics {
                            let hdr = xhr.headersDurationMs.map { "响应头 \($0) ms" } ?? "等待响应"
                            let total = xhr.totalDurationMs.map { " · 完成 \($0) ms" } ?? ""
                            metricRow(title: "XHR 通道", value: "\(hdr)\(total)")
                        }
                        if let ws = last.webSocketMetrics {
                            let conn = ws.connectDurationMs.map { "握手 \($0) ms" } ?? "未握手"
                            let dur = ws.connectionDurationMs.map { " · 持续 \($0) ms" } ?? ""
                            metricRow(title: "WebSocket 通道", value: "\(conn)\(dur)")
                        }
                    }

                    if let runtimeSelfCheck {
                        Text(runtimeSelfCheck)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    HStack(spacing: 12) {
                        Button("运行页面指纹自检") {
                            Task { await runLiveSelfCheck() }
                        }
                        .font(.footnote.weight(.medium))
                        Spacer()
                        Button("复制脱敏诊断报告") {
                            UIPasteboard.general.string = SwitchDiagnostics.shared.exportSanitizedReport()
                            runtimeSelfCheck = "已复制最近 \(SwitchDiagnostics.shared.switches.count) 次空间切换脱敏诊断报告到剪贴板。"
                        }
                        .font(.footnote)
                    }
                    .padding(.top, 4)
                }
                .padding(.top, 8)
            } label: {
                Label("空间隔离与指纹自检", systemImage: "lock.shield")
                    .font(.subheadline.weight(.medium))
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private func nodeRow(node: ProxyNode, subscriptionID: UUID) -> some View {
        let isCurrent = currentSpace.proxy.nodeLabel == node.label
            && currentSpace.proxy.subscriptionID == subscriptionID.uuidString
        let flag = flagEmoji(for: node.country)
        let speedResult = speedTestStore.results[node.id]

        return HStack(spacing: 10) {
            Circle()
                .fill(nodeDotColor(speedResult))
                .frame(width: 8, height: 8)

            Text(flag.isEmpty ? node.label : "\(flag) \(node.label)")
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            nodeSpeedLabel(speedResult)

            if switchingNode && isCurrent {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture {
            guard !switchingNode else { return }
            Task { await switchNode(node, subscriptionID: subscriptionID) }
        }
        .contextMenu {
            Button {
                Task { await speedTestStore.test(node: node) }
            } label: {
                Label("长按测速（实时延迟）", systemImage: "speedometer")
            }
            Button {
                Task { await switchNode(node, subscriptionID: subscriptionID) }
            } label: {
                Label("切换到此节点", systemImage: "arrow.right.circle")
            }
        }
    }

    private func nodeDotColor(_ result: SpeedTestStore.Result?) -> Color {
        switch result {
        case .ms(let ms):
            if ms < 300 { return .green }
            if ms <= 800 { return .orange }
            return .red
        case .testing: return .orange
        case .failed: return .red
        case nil: return .secondary.opacity(0.4)
        }
    }

    @ViewBuilder
    private func nodeSpeedLabel(_ result: SpeedTestStore.Result?) -> some View {
        switch result {
        case .ms(let ms):
            Text("\(ms) ms")
                .font(.caption.monospacedDigit())
                .foregroundStyle(ms < 300 ? .green : (ms <= 800 ? .orange : .red))
        case .testing:
            ProgressView().controlSize(.mini)
        case .failed(let reason):
            Text(reason)
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
        case nil:
            EmptyView()
        }
    }

    private func metricRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.trailing)
        }
    }

    private func flagEmoji(for country: String?) -> String {
        guard let code = country?.uppercased(), code.count == 2 else { return "" }
        let base: UInt32 = 127397
        var scalars = String.UnicodeScalarView()
        for v in code.unicodeScalars {
            if let s = UnicodeScalar(base + v.value) { scalars.append(s) }
        }
        return String(scalars)
    }

    private func scoreColor(for report: ProxyManager.IPPurityReport) -> Color {
        guard report.isAllowed else { return .red }
        if report.purityScore >= 85 { return .green }
        if report.purityScore >= 60 { return .orange }
        return .red
    }

    private func runCheck() async {
        loading = true
        authStatus = lockController.capabilityStatus()
        vpnReport = ProxyManager.detectExternalVPN()
        await ContentBlocker.prepare()

        let dataStore = WKWebsiteDataStore(forIdentifier: currentSpace.dataStoreID)
        let coreSnap = CoreManager.shared.activeSnapshot()
        let coreAlive = (currentSpace.proxy.kind != .local)
            || (coreSnap.state == .running && coreSnap.ownerID == currentSpace.id)

        let layered = await ProxyManager.diagnoseLayeredHealth(
            for: currentSpace,
            dataStore: dataStore,
            coreAlive: coreAlive,
            coreError: CoreManager.shared.lastError,
            networkChanged: CoreManager.shared.networkChangedSinceVerification
        )
        layeredHealth = layered
        report = layered.purityReport
        if let checked = layered.purityReport, let ip = checked.exitIP {
            store.updatePinnedExitIP(ip, countryCode: checked.countryCode, for: currentSpace.id)
        }
        lastCheckedAt = Date()
        loading = false
    }

    private func runRecovery() async {
        recoveringProxy = true
        switchError = nil
        let result = await store.recoverProxy(for: currentSpace.id, subscriptionStore: subscriptionStore)
        if !result.succeeded {
            switchError = "\(result.message)（阶段：\(result.stage)）"
        } else {
            browserState.reload()
        }
        recoveringProxy = false
        await runCheck()
    }

    private func switchNode(_ node: ProxyNode, subscriptionID: UUID) async {
        switchingNode = true
        switchError = nil
        let prevNode: ProxyNode? = {
            guard let oldSubID = UUID(uuidString: currentSpace.proxy.subscriptionID ?? ""),
                  let oldLabel = currentSpace.proxy.nodeLabel else { return nil }
            return subscriptionStore.node(subscriptionID: oldSubID, label: oldLabel)
        }()
        do {
            try await store.applyProxy(node: node, subscriptionID: subscriptionID, to: currentSpace, previousNode: prevNode)
            browserState.reload()
            await runCheck()
        } catch {
            switchError = error.localizedDescription
        }
        switchingNode = false
    }

    private func runLiveSelfCheck() async {
        guard let webView = browserState.webView else {
            runtimeSelfCheck = "当前网页尚未挂载，请先完成代理连接。"
            return
        }
        let js = FingerprintAudit.liveSelfCheckScriptSource()
        let blockedHostsCheck = !SingBoxConfig.blockedSuffixes.isEmpty || ContentBlocker.hasAuthConflict()
        do {
            if let raw = try await webView.evaluateJavaScript(js) as? String {
                let mismatches = FingerprintAudit.compare(jsonString: raw, expected: currentSpace.fingerprint)
                let routeStatus = blockedHostsCheck ? "路由校验异常：存在误拦域名" : "路由放行校验通过"
                if mismatches.isEmpty {
                    runtimeSelfCheck = "\(routeStatus) · 指纹预期与页面实际完全一致（Worker/TLS 属系统边界）"
                } else {
                    let details = mismatches.map { "\($0.field): 预期 \($0.expected) / 实际 \($0.actual)" }.joined(separator: "；")
                    runtimeSelfCheck = "\(routeStatus) · 发现 \(mismatches.count) 项差异：\(details)"
                }
            }
        } catch {
            runtimeSelfCheck = "自检读取失败：\(error.localizedDescription)"
        }
    }
}
