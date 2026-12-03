import SwiftUI

/// 设置：App 的全部主功能都在这里，但不全堆在一页上。
/// 点一行，进一个独立页面，更简便：
/// - 空间 → SpacesView（列表、新建、编辑）；
/// - 代理订阅 → SubscriptionsView（导入链接、订阅列表、节点列表）。
/// - 安全：面容 ID、断网保护。
/// - 关于：致谢蜂窝。
/// 设置是弹窗，不占主界面位置。
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore

    @AppStorage("faceIDLock") private var faceIDLock = false
    @AppStorage("httpsOnly") private var httpsOnly = true
    @State private var blockerEnabled = ContentBlocker.isEnabled
    @State private var statusBanner: String?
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
                }

                // 安全
                Section("安全") {
                    Toggle("面容 ID 锁定", isOn: $faceIDLock)
                    Toggle("强制防 HTTP 降级重定向", isOn: $httpsOnly)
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
                    Text("无代理或 IP 校验不通过时默认强制断网（绝不直连）；浏览器语言固定英文 en-US，时区按代理国家生成。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("诊断与配置备份") {
                    Button("复制空间切换脱敏诊断报告") {
                        UIPasteboard.general.string = SwitchDiagnostics.shared.exportSanitizedReport()
                        statusBanner = "已复制脱敏诊断报告（不含 Cookie、Token 与聊天内容）"
                    }
                    Button("复制空间配置加密前 JSON 备份") {
                        if let data = try? SpaceBackupService.exportJSON(spaces: store.spaces),
                           let str = String(data: data, encoding: .utf8) {
                            UIPasteboard.general.string = str
                            statusBanner = "已复制 \(store.spaces.count) 个空间的可迁移配置（不含网页 Cookie 与订阅密钥）"
                        }
                    }
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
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

                // 关于
                Section("关于") {
                    Button("致谢与参考项目") { showCredits = true }
                    Text("Kairo v0.7.1")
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
