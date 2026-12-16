import SwiftUI
import UniformTypeIdentifiers

/// 设置：App 的全部主功能都在这里，按模块拆成独立子页面：
/// - 空间 → SpacesView（列表、新建、编辑）；
/// - 代理订阅 → SubscriptionsView（导入链接、订阅列表、节点列表）；
/// - 缓存管理 → StorageCacheView；
/// - 安全 → SecuritySettingsView（面容 ID / 设备密码锁、HTTPS 升级、追踪器拦截）；
/// - 诊断与配置备份 → DiagnosticsBackupView（脱敏诊断报告、可迁移空间备份）。
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore

    @State private var showCredits = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        SpacesView()
                    } label: {
                        Label("空间", systemImage: "person.2")
                    }
                    NavigationLink {
                        SubscriptionsView()
                    } label: {
                        Label("代理订阅", systemImage: "globe")
                    }
                    NavigationLink {
                        StorageCacheView()
                    } label: {
                        Label("缓存管理", systemImage: "internaldrive")
                    }
                    NavigationLink {
                        SentinelView()
                    } label: {
                        Label("安全中心（Sentinel）", systemImage: "lock.shield")
                    }
                }

                // 只有本地安全存储出现问题时才显示，不增加日常界面负担。
                if let error = store.persistenceError ?? subscriptionStore.persistenceError {
                    Section("本地数据保护") {
                        Label("加密存储暂不可用", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                        Text("为了避免覆盖原有空间或订阅数据，应用已停止写入受影响的本地文件。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("关于") {
                    Button("致谢与参考项目") { showCredits = true }
                    Text("Kairo v\(AppVersion.current) (Build \(AppVersion.build))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showCredits) {
                CreditsView()
            }
        }
    }
}

/// 诊断与配置备份子页面：导出已深度脱敏的切换诊断报告与空间可迁移配置备份。
struct DiagnosticsBackupView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var lockController: AppLockController
    @EnvironmentObject private var browserState: BrowserState
    @State private var statusBanner: String?

    var body: some View {
        List {
            Section("诊断日志") {
                Button("复制启动与运行参数自检日志") {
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
                    statusBanner = "已复制启动与运行参数自检日志（已脱敏，仅限本机剪贴板，2 分钟后自动清除）"
                }
                Button("复制空间切换脱敏诊断报告") {
                    let report = SwitchDiagnostics.shared.exportSanitizedReport()
                    UIPasteboard.general.setItems(
                        [[UTType.utf8PlainText.identifier: report]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                    )
                    statusBanner = "已复制脱敏诊断报告（仅限本机剪贴板，2 分钟后自动清除）"
                }
                Text("诊断系统仅记录请求阶段耗时与状态码，严格分离 SSE / XHR / WebSocket 通道，绝不读取请求体、响应体或 Cookie。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("配置备份") {
                Text(SecureFileStore.keychainPostureNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("复制空间配置加密前 JSON 备份") {
                    do {
                        let data = try SpaceBackupService.exportJSON(spaces: store.spaces)
                        if let str = String(data: data, encoding: .utf8) {
                            UIPasteboard.general.setItems(
                                [[UTType.utf8PlainText.identifier: str]],
                                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                            )
                            statusBanner = "已复制 \(store.spaces.count) 个空间的可迁移配置（仅限本机剪贴板，2 分钟后自动清除）"
                        }
                    } catch {
                        statusBanner = "导出备份失败：\(error.localizedDescription)"
                    }
                }
            }

            if let statusBanner {
                Section {
                    Text(statusBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("诊断与配置备份")
        .navigationBarTitleDisplayMode(.inline)
    }
}
