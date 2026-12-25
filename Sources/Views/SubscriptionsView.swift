import SwiftUI

/// 代理订阅：设置里的一个独立页面。
/// 点设置 → 代理订阅，进来就是这一页：导入链接、订阅列表、节点列表，
/// 不用全堆在设置的主列表里。订阅存在 App 这一层，
/// 新建空间时直接从里面挑节点。
struct SubscriptionsView: View {
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore

    @State private var subscriptionURL = ""
    @State private var importing = false
    @State private var refreshing = false
    @State private var importMessage: String?

    var body: some View {
        List {
            Section {
                SecureField("粘贴订阅链接（https://…）", text: $subscriptionURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .privacySensitive()
                Button {
                    Task { await importSubscription() }
                } label: {
                    if importing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Text("导入订阅")
                    }
                }
                .disabled(subscriptionURL.trimmingCharacters(in: .whitespaces).isEmpty || importing)
                if let importMessage {
                    Text(importMessage).font(.footnote).foregroundStyle(.secondary)
                }
                Text("订阅链接只在 HTTPS 下拉取，失败不清空旧节点。支持 Clash YAML、sing-box JSON、base64 节点列表。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("已导入的订阅") {
                if subscriptionStore.subscriptions.isEmpty {
                    Text("还没有导入订阅。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(subscriptionStore.subscriptions) { sub in
                        NavigationLink {
                            SubscriptionDetailView(subscription: sub)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.name).font(.body)
                                let aiCount = sub.nodes.filter { AIRegionPolicy.isSupported(countryCode: $0.country) }.count
                                Text("AI 可用 \(aiCount) / 共 \(sub.nodes.count) 个节点 · \(sub.lastUpdated.formatted(date: .abbreviated, time: .omitted))更新")
                                    .font(.caption).foregroundStyle(.secondary)
                                // 跳过的节点要写出来：订阅里有、我们没用上的，
                                // 不能让用户以为订阅只有这几个节点。
                                if !sub.skipped.isEmpty {
                                    Text("跳过 \(sub.skipped.count) 个节点")
                                        .font(.caption).foregroundStyle(.orange)
                                }
                                if let err = subscriptionStore.lastRefreshErrors[sub.id] {
                                    Text("更新失败：\(err)")
                                        .font(.caption).foregroundStyle(.red).lineLimit(1)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                subscriptionStore.deleteSubscription(sub)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                Task { await refreshOne(sub) }
                            } label: {
                                Label("更新", systemImage: "arrow.clockwise")
                            }
                            .tint(.blue)
                        }
                        .contextMenu {
                            Button {
                                Task { await refreshOne(sub) }
                            } label: {
                                Label("更新订阅", systemImage: "arrow.clockwise")
                            }
                            Button("测速") {
                                Task { await speedTestStore.testAll(nodes: sub.nodes) }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("代理订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await refreshAll() }
                } label: {
                    if refreshing {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Label("全部刷新", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(subscriptionStore.subscriptions.isEmpty || refreshing || importing)
            }
        }
    }

    private func refreshOne(_ sub: Subscription) async {
        refreshing = true
        defer { refreshing = false }
        do {
            let count = try await subscriptionStore.refresh(sub)
            importMessage = "「\(sub.name)」已更新，当前 \(count) 个节点。"
        } catch {
            importMessage = "「\(sub.name)」更新失败：\(error.localizedDescription)"
        }
    }

    private func refreshAll() async {
        refreshing = true
        defer { refreshing = false }
        let ok = await subscriptionStore.refreshAll()
        let total = subscriptionStore.subscriptions.count
        if ok == total {
            importMessage = "已刷新 \(ok) 个订阅，节点都是最新的。"
        } else {
            importMessage = "刷新了 \(ok)/\(total) 个订阅，没刷新的保留了旧节点。"
        }
    }

    private func importSubscription() async {
        importing = true
        importMessage = nil
        defer { importing = false }
        do {
            let sub = try await subscriptionStore.importSubscription(
                urlString: subscriptionURL, name: nil)
            // 跳过的节点也写清楚，比如“跳过 35 个”——不能悄悄少了。
            if sub.skipped.isEmpty {
                importMessage = "导入成功，\(sub.nodes.count) 个节点。"
            } else {
                importMessage = "导入成功，\(sub.nodes.count) 个节点，跳过 \(sub.skipped.count) 个（点进订阅看原因）。"
            }
            subscriptionURL = ""
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }
}

/// 一个订阅的节点列表：点一个节点就换成当前空间的代理，立刻生效。
private struct SubscriptionDetailView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var browserState: BrowserState
    @EnvironmentObject private var speedTestStore: SpeedTestStore

    let subscription: Subscription
    @State private var switchingNodeID: UUID?
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var isRefreshingSub = false
    @State private var pendingInsecureNode: ProxyNode?
    @State private var onlyShowAvailable = false
    @State private var testTargetAI: AIProvider? = nil

    private var liveSubscription: Subscription {
        subscriptionStore.subscription(id: subscription.id) ?? subscription
    }

    var body: some View {
        List {
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
            }
            if let infoMessage {
                Text(infoMessage).font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button {
                    Task {
                        isRefreshingSub = true
                        errorMessage = nil
                        infoMessage = nil
                        defer { isRefreshingSub = false }
                        do {
                            let count = try await subscriptionStore.refresh(liveSubscription)
                            infoMessage = "已更新订阅，当前 \(count) 个节点。"
                        } catch {
                            errorMessage = "更新订阅失败：\(error.localizedDescription)"
                        }
                    }
                } label: {
                    if isRefreshingSub {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在更新订阅…")
                        }
                    } else {
                        Label("更新此订阅", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(isRefreshingSub)
                Picker("测速目标", selection: $testTargetAI) {
                    Text("通用（快速探针）").tag(AIProvider?.none)
                    ForEach([AIProvider.muse, .chatgpt, .claude, .grok], id: \.self) { provider in
                        Text(provider.label).tag(Optional(provider))
                    }
                }
                .pickerStyle(.menu)
                Toggle("仅显示可用节点", isOn: $onlyShowAvailable)
                Button("测速全部节点") {
                    let target = testTargetAI?.homepageURL
                    Task { await speedTestStore.testAll(nodes: liveSubscription.nodes, targetURL: target) }
                }
                Text("并行探活 + 内核测速；不可用节点自动置灰且禁止选择，长按可单独重测。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(liveSubscription.nodes.filter { !onlyShowAvailable || !speedTestStore.isUnavailable($0) }) { node in
                let isCurrent = store.activeSpace?.proxy.subscriptionID == subscription.id.uuidString && store.activeSpace?.proxy.nodeLabel == node.label
                let isSwitching = switchingNodeID == node.id
                let regionSupported = AIRegionPolicy.isSupported(countryCode: node.country)
                let isFailed: Bool = {
                    if case .failed = speedTestStore.result(for: node.id) { return true }
                    return false
                }()
                let isQuarantined = node.quarantined
                let unavailable = isQuarantined || !regionSupported || isFailed
                Button {
                    if node.skipCertVerify && !node.allowInsecureConfirmed {
                        pendingInsecureNode = node
                    } else {
                        Task { await switchTo(node) }
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(node.label)
                                .font(.body)
                                .lineLimit(1)
                                .foregroundStyle(unavailable ? .tertiary : .primary)
                            Text("\(node.proto.uppercased()) · \(node.host):\(node.port)")
                                .font(.caption).foregroundStyle(unavailable ? .tertiary : .secondary)
                            if node.skipCertVerify {
                                Text(node.allowInsecureConfirmed
                                     ? "已确认跳过代理 TLS 证书校验（网站 HTTPS 仍校验）"
                                     : "默认校验证书（订阅要求跳过 TLS 校验，点击需确认）")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            if isQuarantined {
                                Text("已隔离 · 不会自动切换或选中")
                                    .font(.caption).foregroundStyle(.orange)
                            } else if !regionSupported {
                                Text("不可用 · AI 不支持该地区（\(node.country ?? "受限")）")
                                    .font(.caption).foregroundStyle(.red)
                            } else if isFailed {
                                Text("不可用")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if regionSupported {
                            latencyView(for: node)
                        }
                        if isSwitching {
                            ProgressView().scaleEffect(0.8)
                        } else if isCurrent {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(isSwitching || unavailable)
                .contextMenu {
                    Button("测速") {
                        Task { await speedTestStore.test(node: node, targetURL: testTargetAI?.homepageURL) }
                    }
                    Button(node.quarantined ? "解除隔离" : "隔离此节点", role: node.quarantined ? nil : .destructive) {
                        do {
                            try subscriptionStore.setQuarantined(!node.quarantined, for: node.id, in: subscription.id)
                        } catch {
                            errorMessage = "更新节点隔离状态失败：\(error.localizedDescription)"
                        }
                    }
                    if node.skipCertVerify {
                        Button(node.allowInsecureConfirmed ? "恢复代理 TLS 证书校验" : "确认跳过代理 TLS 证书校验") {
                            do {
                                try subscriptionStore.setInsecureConfirmed(!node.allowInsecureConfirmed, for: node.id, in: subscription.id)
                            } catch {
                                errorMessage = "保存证书校验设置失败：\(error.localizedDescription)"
                            }
                        }
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(node.quarantined ? "解除隔离" : "隔离") {
                        do {
                            try subscriptionStore.setQuarantined(!node.quarantined, for: node.id, in: subscription.id)
                        } catch {
                            errorMessage = "更新节点隔离状态失败：\(error.localizedDescription)"
                        }
                    }
                    .tint(node.quarantined ? .green : .orange)
                }
            }
            // 跳过的节点：名字 + 为什么，列出来。
            // 订阅里有、我们没用上的，不能悄悄丢掉。
            if !subscription.skipped.isEmpty {
                Section("跳过的节点（\(subscription.skipped.count) 个）") {
                    ForEach(subscription.skipped) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label).font(.body).lineLimit(1)
                            Text(item.reason).font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Text("这些节点订阅里有，但这个版本还用不上（比如协议暂不支持）。已经记下来了，以后支持了再导一次就能用。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text("点一个节点就换成当前空间的代理，立刻生效。VMess / VLESS / Trojan / SS / AnyTLS 节点走进程内内核（v0.3，libbox），点一下就起，起不来这个空间就离线，不会直连。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle(liveSubscription.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "确认代理 TLS 证书校验策略",
            isPresented: Binding(
                get: { pendingInsecureNode != nil },
                set: { if !$0 { pendingInsecureNode = nil } }
            ),
            presenting: pendingInsecureNode
        ) { node in
            Button("确认跳过代理节点 TLS 校验并切换", role: .destructive) {
                pendingInsecureNode = nil
                Task {
                    do {
                        try subscriptionStore.setInsecureConfirmed(true, for: node.id, in: subscription.id)
                        let updated = subscriptionStore.node(subscriptionID: subscription.id, label: node.label) ?? node
                        await switchTo(updated)
                    } catch {
                        errorMessage = "保存证书策略失败：\(error.localizedDescription)"
                    }
                }
            }
            Button("保持默认严格校验证书并尝试切换") {
                pendingInsecureNode = nil
                Task { await switchTo(node) }
            }
            Button("取消", role: .cancel) {
                pendingInsecureNode = nil
            }
        } message: { node in
            Text("节点「\(node.label)」在订阅中要求跳过代理 TLS 证书校验（insecure）。Kairo 默认校验证书以防止中间人篡改；即使跳过代理节点证书校验，目标 AI 网站的端到端 HTTPS 证书仍会由系统与 WebKit 严格校验。")
        }
    }

    private func switchTo(_ node: ProxyNode) async {
        guard let space = store.activeSpace else { return }
        switchingNodeID = node.id
        errorMessage = nil
        defer { switchingNodeID = nil }
        let previousNode = subscriptionStore.node(
            subscriptionID: UUID(uuidString: space.proxy.subscriptionID ?? ""),
            label: space.proxy.nodeLabel
        )
        do {
            try await store.applyProxy(node: node, subscriptionID: subscription.id, to: space, previousNode: previousNode)
            browserState.reload()
        } catch {
            errorMessage = "切换失败，空间状态已回滚：\(error.localizedDescription)"
        }
    }

    /// 节点旁边的延迟：绿 <300ms，黄 <800ms，红是慢或超时。
    @ViewBuilder
    private func latencyView(for node: ProxyNode) -> some View {
        switch speedTestStore.result(for: node.id) {
        case .testing:
            ProgressView().scaleEffect(0.7)
        case .ms(let ms):
            Text("\(ms) ms").font(.caption)
                .foregroundStyle(ms < 300 ? .green : ms < 800 ? .orange : .red)
        case .failed(let reason):
            // 失败要写原因，不能只写“超时”。
            Text(reason).font(.caption).foregroundStyle(.red).lineLimit(1)
        case nil:
            EmptyView()
        }
    }
}
