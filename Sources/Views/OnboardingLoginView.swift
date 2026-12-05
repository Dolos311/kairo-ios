import SwiftUI
import WebKit

/// 新建空间时的底部弹出引导登录页：
/// 1. 先启动内核并通过多源聚合 IP 纯净度与地区校验（命中 CN/HK/MO/RU 等受限地区直接断开不直连）；
/// 2. 以完整页面展示各接口的聚合检测结果与纯净度结论，通过后倒计时 5 秒自动跳转 AI 官网登录；
/// 3. 用户完成登录后点击右上角「保存」，才正式写入 SpaceStore 并显示在主页。
struct OnboardingLoginView: View {
    let draftSpace: Space
    let onSave: (Space) -> Void
    let onCancel: () -> Void

    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @StateObject private var browserState = BrowserState()

    private enum Stage: Equatable {
        case checking
        case failed(String)
        case reportReady
        case browser
    }

    @State private var stage: Stage = .checking
    @State private var purityReport: ProxyManager.IPPurityReport?
    @State private var alignedSpace: Space?
    @State private var countdown: Int = 5
    @State private var checkNonce = 0

    var body: some View {
        NavigationStack {
            Group {
                switch stage {
                case .checking:
                    VStack(spacing: 14) {
                        ProgressView()
                        Text("正在通过空间代理聚合检测多源 IP 纯净度与地区合规…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .failed(let reason):
                    ScrollView {
                        VStack(spacing: 16) {
                            VStack(spacing: 10) {
                                Image(systemName: "shield.slash.fill")
                                    .font(.system(size: 42))
                                    .foregroundStyle(.red)
                                Text("已安全断开 · 绝不直连")
                                    .font(.headline)
                                Text(reason)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(20)
                            .liquidGlassBar()

                            if let report = purityReport {
                                puritySourcesSection(report: report)
                            }

                            HStack(spacing: 12) {
                                Button("重新检测") { checkNonce += 1 }
                                    .buttonStyle(.glassProminent)
                                Button("返回更换节点", role: .cancel) { cancelAndCleanup() }
                                    .buttonStyle(.glass)
                            }
                            .padding(.top, 4)
                        }
                        .padding(16)
                    }

                case .reportReady:
                    ScrollView {
                        VStack(spacing: 16) {
                            if let report = purityReport {
                                VStack(spacing: 10) {
                                    Image(systemName: report.riskWarnings.isEmpty ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                        .font(.system(size: 40))
                                        .foregroundStyle(report.riskWarnings.isEmpty ? .green : .orange)
                                    Text("多源 IP 安全校验通过")
                                        .font(.headline)
                                    Text(report.riskWarnings.isEmpty
                                         ? "出口纯净（未命中受限地区与代理黑名单）"
                                         : "地区合规通过，提示：\(report.riskWarnings.joined(separator: "、"))")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)

                                    HStack(spacing: 8) {
                                        ProgressView()
                                            .scaleEffect(0.8)
                                        Text("\(countdown) 秒后自动跳转 \(draftSpace.ai.label) 登录…")
                                            .font(.footnote.weight(.medium))
                                            .foregroundStyle(.primary)
                                    }
                                    .padding(.top, 4)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(20)
                                .liquidGlassBar()

                                summarySection(report: report)
                                puritySourcesSection(report: report)

                                HStack(spacing: 12) {
                                    Button("立即前往登录") {
                                        stage = .browser
                                    }
                                    .buttonStyle(.glassProminent)

                                    Button("重新检测") {
                                        checkNonce += 1
                                    }
                                    .buttonStyle(.glass)
                                }
                                .padding(.top, 4)
                            }
                        }
                        .padding(16)
                    }

                case .browser:
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(.green)
                            Text("请在下方登录 \(draftSpace.ai.label)，完成后点右上角「保存」添加到主页")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer()
                            Button("IP 报告") {
                                stage = .reportReady
                            }
                            .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial)

                        MuseWebView(space: alignedSpace ?? draftSpace, state: browserState)
                            .id("\(draftSpace.id.uuidString)-\(checkNonce)")
                            .ignoresSafeArea(edges: .bottom)
                    }
                }
            }
            .navigationTitle(stage == .browser ? "登录 \(draftSpace.ai.label)" : "IP 纯净度与地区检测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancelAndCleanup() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { commitAndSave() }
                        .buttonStyle(.glassProminent)
                        .disabled(stage != .browser)
                }
            }
            .interactiveDismissDisabled(true)
            .task(id: checkNonce) {
                await verifyAndConnect()
            }
            .task(id: stage) {
                guard stage == .reportReady else { return }
                countdown = 5
                while countdown > 0 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled || stage != .reportReady { return }
                    countdown -= 1
                }
                if stage == .reportReady {
                    stage = .browser
                }
            }
        }
    }

    @ViewBuilder
    private func summarySection(report: ProxyManager.IPPurityReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("出口概览")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 8) {
                row("出口 IP", value: report.exitIP ?? "未知")
                Divider()
                row("归属地区", value: "\(report.countryCode ?? "--")\(report.city.map { " · \($0)" } ?? "")")
                if let org = report.asnOrg {
                    Divider()
                    row("运营商 / ASN", value: org)
                }
                Divider()
                row("纯净度结论", value: report.riskWarnings.isEmpty ? "纯净 / 原生" : report.riskWarnings.joined(separator: "、"))
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder
    private func puritySourcesSection(report: ProxyManager.IPPurityReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("多源聚合接口检测明细（均走空间代理）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                ForEach(report.findings) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.sourceName)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            let supported = AIRegionPolicy.isSupported(countryCode: item.countryCode)
                            Text(item.countryCode ?? "--")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(supported ? Color.green.opacity(0.15) : Color.red.opacity(0.2), in: Capsule())
                        }
                        Text("IP：\(item.ip ?? "未知")\(item.city.map { " · \($0)" } ?? "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let org = item.asnOrg {
                            Text("ASN：\(org)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            Label(item.isTor ? "Tor 出口" : "非 Tor", systemImage: item.isTor ? "xmark.circle.fill" : "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(item.isTor ? .red : .green)
                            Label(item.isProxyOrHosting ? "代理/机房标记" : "无代理标记", systemImage: item.isProxyOrHosting ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(item.isProxyOrHosting ? .orange : .green)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }

    private func row(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.trailing)
        }
    }

    private func verifyAndConnect() async {
        stage = .checking
        purityReport = nil
        do {
            if draftSpace.proxy.kind == .local,
               let subID = UUID(uuidString: draftSpace.proxy.subscriptionID ?? ""),
               let label = draftSpace.proxy.nodeLabel,
               let node = subscriptionStore.node(subscriptionID: subID, label: label) {
                try await CoreManager.shared.startCore(for: draftSpace, node: node)
            }
            let report = await ProxyManager.checkIPPurity(proxy: draftSpace.proxy)
            purityReport = report
            guard report.isAllowed else {
                CoreManager.shared.stopCore(for: draftSpace)
                stage = .failed(report.blockedReason ?? "出口 IP 未通过安全校验，已断开不直连。")
                return
            }
            if let cc = report.countryCode, !draftSpace.fingerprint.isCoherent(with: cc) {
                CoreManager.shared.stopCore(for: draftSpace)
                stage = .failed("实际出口地区为 \(cc)，与空间指纹时区 \(draftSpace.fingerprint.timeZoneID) 不一致，已断开不直连。")
                return
            }
            var workingSpace = draftSpace
            if let realTZ = report.timeZoneID,
               TimeZone(identifier: realTZ) != nil,
               AIRegionPolicy.isSupportedFingerprint(timeZoneID: realTZ, locale: workingSpace.fingerprint.locale, language: workingSpace.fingerprint.language) {
                workingSpace.fingerprint.timeZoneID = realTZ
            }
            alignedSpace = workingSpace
            await ContentBlocker.prepare()
            guard SingBoxConfig.blockedSuffixes.isEmpty && !ContentBlocker.hasAuthConflict() else {
                CoreManager.shared.stopCore(for: draftSpace)
                stage = .failed("检测到与 AI 登录域冲突的拦截规则，已中止加载以防登录异常。")
                return
            }
            let dataStore = WKWebsiteDataStore(forIdentifier: draftSpace.dataStoreID)
            try await ProxyManager.apply(space: draftSpace, to: dataStore)
            if draftSpace.proxy.kind == .local,
               let subID = UUID(uuidString: draftSpace.proxy.subscriptionID ?? ""),
               let label = draftSpace.proxy.nodeLabel,
               let node = subscriptionStore.node(subscriptionID: subID, label: label) {
                CoreManager.shared.markNodeVerified(node)
            }
            stage = .reportReady
        } catch {
            CoreManager.shared.stopCore(for: draftSpace)
            stage = .failed(error.localizedDescription + " 已断开连接，不会直连。")
        }
    }

    private func commitAndSave() {
        var finalized = alignedSpace ?? draftSpace
        finalized.setupConfirmed = true
        finalized.pinnedExitIP = purityReport?.exitIP
        finalized.pinnedExitCountry = purityReport?.countryCode?.uppercased()
        if finalized.proxy.kind == .local,
           let subID = UUID(uuidString: finalized.proxy.subscriptionID ?? ""),
           let label = finalized.proxy.nodeLabel,
           let node = subscriptionStore.node(subscriptionID: subID, label: label) {
            finalized.lastAppliedNode = node
        }
        let currentURL = browserState.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentURL.isEmpty {
            finalized.lastURL = currentURL
        }
        onSave(finalized)
    }

    private func cancelAndCleanup() {
        CoreManager.shared.stopCore(for: draftSpace)
        let storeID = draftSpace.dataStoreID
        Task {
            await SpaceStore.discardDraftDataStore(id: storeID)
        }
        onCancel()
    }
}
