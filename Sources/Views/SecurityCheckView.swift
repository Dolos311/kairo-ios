import SwiftUI

/// 菜单内一键「安全体检」页面：
/// 实时核查当前空间的 4 源出口 IP 纯净度、粘性 IP（pinnedExitIP）是否漂移、
/// 数据仓库隔离绑定、零噪点指纹策略以及 WKContentRuleList 底层拦截状态。
struct SecurityCheckView: View {
    let space: Space
    @Environment(\.dismiss) private var dismiss

    @State private var loading = true
    @State private var report: ProxyManager.IPPurityReport?

    var body: some View {
        NavigationStack {
            List {
                Section("空间隔离与反检测状态") {
                    LabeledContent("数据仓库隔离", value: "独立 UUID (\(space.dataStoreID.uuidString.prefix(8))…)")
                    LabeledContent("指纹模式", value: space.canvasFarbling ? "1-bit 微扰模式" : "零噪点原生模式（推荐）")
                    LabeledContent("时区 / 语言", value: "\(space.fingerprint.timeZoneID) · \(space.fingerprint.language)")
                    LabeledContent("WebRTC / WebAuthn", value: "已屏蔽防泄漏")
                    LabeledContent("底层追踪拦截", value: ContentBlocker.cachedRuleList != nil ? "WKContentRuleList 已启用" : "未就绪")
                }

                Section("粘性 IP 与多源纯净度") {
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在通过空间代理聚合检测 4 个 IP 源…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    } else if let report {
                        LabeledContent("当前出口 IP", value: report.exitIP ?? "未知")
                        LabeledContent("锚定出口 IP", value: space.pinnedExitIP ?? "首次连接后自动锚定")
                        if let pinned = space.pinnedExitIP, let current = report.exitIP {
                            LabeledContent("粘性 IP 校验") {
                                Text(pinned == current ? "一致（未漂移）" : "已漂移（原 \(pinned)）")
                                    .foregroundStyle(pinned == current ? .green : .orange)
                            }
                        }
                        LabeledContent("地区与纯净度") {
                            Text(report.summaryText)
                                .foregroundStyle(report.isAllowed ? (report.riskWarnings.isEmpty ? .green : .orange) : .red)
                                .multilineTextAlignment(.trailing)
                        }
                        if let org = report.asnOrg {
                            LabeledContent("运营商 / ASN", value: org)
                        }
                    } else {
                        Text("当前空间未启用代理，保持离线。")
                            .foregroundStyle(.secondary)
                    }
                }

                if let report, !report.findings.isEmpty {
                    Section("多源检测明细") {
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
            }
            .navigationTitle("安全体检 · \(space.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("重新检测") {
                        Task { await runCheck() }
                    }
                    .disabled(loading)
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

    private func runCheck() async {
        guard space.proxyEnabled, space.proxy.kind != .none else {
            loading = false
            report = nil
            return
        }
        loading = true
        await ContentBlocker.prepare()
        report = await ProxyManager.checkIPPurity(proxy: space.proxy)
        loading = false
    }
}
