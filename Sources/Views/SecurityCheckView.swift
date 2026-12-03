import SwiftUI

/// 空间「IP 纯净度、地址风险与 VPN 控制」面板：
/// - 首屏直接展示当前空间代理状态（VPN 开关）、出口 IP 纯净度评分（0–100）与地址风险；
/// - 节点更换、编辑空间、4 源检测明细、隔离与指纹状态默认全部折叠（DisclosureGroup = false），保持极简清爽。
struct SecurityCheckView: View {
    let space: Space
    var onEditSpace: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var browserState: BrowserState

    @State private var loading = true
    @State private var switchingNode = false
    @State private var switchError: String?
    @State private var report: ProxyManager.IPPurityReport?

    // 所有次级区块默认不展开
    @State private var showNodeSwitcher = false
    @State private var showEditSpaceSection = false
    @State private var showFindings = false
    @State private var showIsolation = false

    private var currentSpace: Space {
        store.spaces.first(where: { $0.id == space.id }) ?? space
    }

    var body: some View {
        NavigationStack {
            List {
                // 核心区：VPN 开关 + IP 纯净度与地址风险（唯一默认展示区）
                Section("IP 纯净度与地址风险") {
                    Toggle("启用空间代理 (VPN)", isOn: Binding(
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
                    .disabled(currentSpace.proxy.kind == .none && !currentSpace.proxyEnabled)

                    if currentSpace.proxy.kind == .none {
                        Text("当前空间尚未绑定节点，请在下方展开「切换 / 修改节点」选择一个可用节点。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if !currentSpace.proxyEnabled {
                        Label("VPN 已关闭，当前空间保持离线（绝不直连）", systemImage: "wifi.slash")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在通过空间代理聚合检测 4 个 IP 源与风险等级…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if let report {
                        LabeledContent("风险评估") {
                            Text(report.riskLevelText)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(scoreColor(for: report))
                        }
                        LabeledContent("出口 IP", value: report.exitIP ?? "未知")
                        LabeledContent("归属地") {
                            let loc = [report.countryCode, report.city].compactMap { $0 }.joined(separator: " · ")
                            Text(loc.isEmpty ? "未知" : loc)
                        }
                        if let org = report.asnOrg {
                            LabeledContent("运营商 / ASN", value: org)
                        }
                        if let pinned = currentSpace.pinnedExitIP, let current = report.exitIP {
                            LabeledContent("粘性 IP 校验") {
                                Text(pinned == current ? "一致（未漂移）" : "已漂移（原 \(pinned)）")
                                    .foregroundStyle(pinned == current ? .green : .orange)
                            }
                        }
                        if let blocked = report.blockedReason {
                            Label(blocked, systemImage: "xmark.shield.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        } else if !report.riskWarnings.isEmpty {
                            Label("风险提示：\(report.riskWarnings.joined(separator: " / "))", systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }

                    if let switchError {
                        Text(switchError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                // 以下全部默认折叠（isExpanded = false）
                Section("快捷管理（默认折叠）") {
                    DisclosureGroup("修改 / 切换代理节点", isExpanded: $showNodeSwitcher) {
                        if subscriptionStore.subscriptions.isEmpty {
                            Text("暂无订阅，请前往「设置 → 代理订阅」导入。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(subscriptionStore.subscriptions) { sub in
                                let aiNodes = sub.nodes.filter {
                                    $0.country.map { AIRegionPolicy.isSupported(countryCode: $0) } ?? true
                                }
                                if !aiNodes.isEmpty {
                                    Text(sub.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    ForEach(aiNodes) { node in
                                        let isCurrent = currentSpace.proxy.nodeLabel == node.label
                                            && currentSpace.proxy.subscriptionID == sub.id.uuidString
                                        Button {
                                            Task { await switchNode(node, subscriptionID: sub.id) }
                                        } label: {
                                            HStack {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(node.label)
                                                        .font(.subheadline)
                                                        .foregroundStyle(.primary)
                                                    if let ms = node.latencyMs {
                                                        Text("\(ms) ms")
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                                Spacer()
                                                if switchingNode && isCurrent {
                                                    ProgressView()
                                                } else if isCurrent {
                                                    Image(systemName: "checkmark")
                                                        .foregroundStyle(.tint)
                                                }
                                            }
                                        }
                                        .disabled(switchingNode)
                                    }
                                }
                            }
                        }
                    }

                    if let onEditSpace {
                        DisclosureGroup("修改空间名称、头像与 AI", isExpanded: $showEditSpaceSection) {
                            Button {
                                dismiss()
                                onEditSpace()
                            } label: {
                                Label("进入空间编辑页", systemImage: "slider.horizontal.3")
                            }
                        }
                    }

                    if let report, !report.findings.isEmpty {
                        DisclosureGroup("多源检测明细（\(report.findings.count) 源）", isExpanded: $showFindings) {
                            ForEach(report.findings) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(item.sourceName).font(.subheadline.weight(.semibold))
                                        Spacer()
                                        Text(item.countryCode ?? "--")
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(AIRegionPolicy.isSupported(countryCode: item.countryCode) ? Color.green.opacity(0.15) : Color.red.opacity(0.2), in: Capsule())
                                    }
                                    Text("IP：\(item.ip ?? "未知")\(item.city.map { " · \($0)" } ?? "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let org = item.asnOrg {
                                        Text("ASN：\(org)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }

                    DisclosureGroup("空间隔离与零噪点指纹", isExpanded: $showIsolation) {
                        LabeledContent("数据仓库", value: "独立 UUID (\(currentSpace.dataStoreID.uuidString.prefix(8))…)")
                        LabeledContent("指纹模式", value: currentSpace.canvasFarbling ? "1-bit 微扰模式" : "零噪点原生模式")
                        LabeledContent("时区 / 语言", value: "\(currentSpace.fingerprint.timeZoneID) · \(currentSpace.fingerprint.language)")
                        LabeledContent("WebRTC / WebAuthn", value: "已屏蔽防泄漏")
                        LabeledContent("底层拦截", value: ContentBlocker.cachedRuleList != nil ? "WKContentRuleList 已启用" : "未就绪")
                    }
                }
            }
            .navigationTitle("IP 与 VPN · \(currentSpace.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("重新检测") {
                        Task { await runCheck() }
                    }
                    .disabled(loading || switchingNode || !currentSpace.proxyEnabled)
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

    private func scoreColor(for report: ProxyManager.IPPurityReport) -> Color {
        guard report.isAllowed else { return .red }
        if report.purityScore >= 85 { return .green }
        if report.purityScore >= 60 { return .orange }
        return .red
    }

    private func runCheck() async {
        guard currentSpace.proxyEnabled, currentSpace.proxy.kind != .none else {
            loading = false
            report = nil
            return
        }
        loading = true
        await ContentBlocker.prepare()
        report = await ProxyManager.checkIPPurity(proxy: currentSpace.proxy)
        loading = false
    }

    private func switchNode(_ node: ProxyNode, subscriptionID: UUID) async {
        switchingNode = true
        switchError = nil
        do {
            try await store.applyProxy(node: node, subscriptionID: subscriptionID, to: currentSpace)
            browserState.reload()
            await runCheck()
        } catch {
            switchError = error.localizedDescription
        }
        switchingNode = false
    }
}
