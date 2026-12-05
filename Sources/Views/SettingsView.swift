import SwiftUI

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
                        SecuritySettingsView()
                    } label: {
                        Label("安全与备份", systemImage: "lock.shield")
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
                    Text("Kairo v0.7.6")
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

/// 安全设置子页面：应用锁（Fail-Closed）、HTTPS 强制升级、轻量追踪器拦截与隔离策略说明。
private struct SecuritySettingsView: View {
    @EnvironmentObject private var lockController: AppLockController
    @AppStorage("faceIDLock") private var faceIDLock = false
    @AppStorage("httpsOnly") private var httpsOnly = true
    @State private var blockerEnabled = ContentBlocker.isEnabled
    @State private var statusBanner: String?

    var body: some View {
        List {
            Section("应用访问保护") {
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
                Text("开启后采用 Fail-Closed 策略：后台切回自动重新锁定；若设备生物识别不可用或验证失败/取消，均保持锁定并支持设备密码回退，绝不自动放行。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("传输与防追踪") {
                Toggle("强制防 HTTP 降级与子资源升级", isOn: $httpsOnly)
                Text("覆盖主框架 http:// 跳转、fetch / XHR / WebSocket / sendBeacon 与动态 DOM 子资源升级（排除 localhost / 127.0.0.1）；WebKit 预解析器在脚本执行前发起的极早期标签请求受系统公开 API 限制无法拦截。")
                    .font(.caption).foregroundStyle(.secondary)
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

            Section("诊断与配置备份") {
                NavigationLink {
                    DiagnosticsBackupView()
                } label: {
                    Label("诊断日志与空间配置备份", systemImage: "stethoscope")
                }
            }

            Section("隔离边界说明") {
                Text("无代理或 IP 校验不通过时默认强制断网（绝不直连）；代理节点默认严格校验证书；浏览器语言固定英文 en-US，时区按代理国家生成。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("安全与备份")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 诊断与配置备份子页面：导出已深度脱敏的切换诊断报告与空间可迁移配置备份。
private struct DiagnosticsBackupView: View {
    @EnvironmentObject private var store: SpaceStore
    @State private var statusBanner: String?

    var body: some View {
        List {
            Section("诊断日志") {
                Button("复制空间切换脱敏诊断报告") {
                    UIPasteboard.general.string = SwitchDiagnostics.shared.exportSanitizedReport()
                    statusBanner = "已复制脱敏诊断报告（已剥离 URL 参数、Token、API Key 与聊天内容）"
                }
                Text("诊断系统仅记录请求阶段耗时与状态码，严格分离 SSE / XHR / WebSocket 通道，绝不读取请求体、响应体或 Cookie。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section("配置备份") {
                Button("复制空间配置加密前 JSON 备份") {
                    do {
                        let data = try SpaceBackupService.exportJSON(spaces: store.spaces)
                        if let str = String(data: data, encoding: .utf8) {
                            UIPasteboard.general.string = str
                            statusBanner = "已复制 \(store.spaces.count) 个空间的可迁移配置（不含网页 Cookie 与订阅密钥）"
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
