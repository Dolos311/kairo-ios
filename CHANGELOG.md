# Changelog

## v0.7.9-P0 (2026-12-05) — P0 存储安全加固

- 配置与日志迁至受保护的 `Application Support/Kairo/` 与 `Application Support/Kairo/Logs/`，关闭 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`，完善损坏恢复与 `KairoP0StorageTests`。
- 应用版本 0.7.9 / Build 79。

## v0.7.8 (2026-12-05) — 悬浮球贴边、外部 VPN 防误报、语言防回退与连接流畅度优化
- **悬浮球贴边修复**：将 `FloatingOrbSizePreferenceKey` 测量放到 `Menu` 外部并修正初始尺寸，保留现有无残影拖动与吸附手势逻辑不变，悬浮球现可真正贴合屏幕左右 4pt 边缘。
- **精简空间安全体检**：从 `SecurityCheckView` 体检列表中移除冗余的 Face ID 检测试项，聚焦于 6 项核心网络与隔离健康状态（Face ID 开关与系统弹窗保留在设置中）。
- **外部 VPN 防误报增强**：`ProxyManager.currentSystemNetworkSnapshot()` 过滤 iOS 系统空闲 `utun` 链路本地（`fe80::` / `169.254.x.x` / `AF_LINK`）接口，仅在存在可路由隧道 IP、`__SCOPED__` 作用域隧道或非本地系统代理时触发外部 VPN 提示，消除未开 VPN 时的误报。
- **内部代理流畅度优化**：优化 `CoreManager.startCore` 端口探测轮询间隔（25ms）并收紧多源 IP 纯净度检测超时（3.5s/4.5s），在不放宽任何安全校验的前提下显著缩短进入与切空间等待时间。
- **修复外部网址返回后变中文**：`BrowserState.load`、HTTPS 升级及 `decidePolicyFor` 全面覆盖 `.backForward`、`.reload`、`.other` 与 `.linkActivated` 主框架 GET 导航，强制附带 `Accept-Language: en-US,en;q=0.9` 并修复 `lastAlignedURL` 粘滞跳过，防止从外部网站返回 Muse 时被系统语言切回中文。
- **版本号更新**：应用版本 0.7.8 / Build 78。

## v0.7.7 (2026-12-05) — 冷启动缓存库闪退与视图环境注入修复
- **内核冷启动防闪退**：`CoreManager` 在冷启动新建 `spaceServer` / `testServer` 前自动清理残留 `cache-space.db` / `cache-test.db`，防止此前异常退出损坏 `bbolt` 缓存库后触发的启动即崩溃循环，并补充 `LibboxNewCommandServer` 与 `reloadService` 节点追踪日志。
- **Sheet 环境变量补齐**：`ContentView` 向 `SettingsView` 与 `CreateSpaceView` 完整注入 `browserState` 与 `speedTestStore`，避免进入订阅详情或空间测速时因缺少 `@EnvironmentObject` 闪退。
- **Face ID 权限与锁屏隔离加固**：在 `project.yml` 的 `info.properties` 中显式写入 `NSFaceIDUsageDescription`，锁定状态下禁止底层 `ContentView` 接收点击与无障碍焦点，并记录认证阶段追踪日志。
- **版本号更新**：应用版本 0.7.7 / Build 77。

## v0.7.6 (2026-12-05) — 全链路审计冲突修复与纵深防御加固

- **修复内容拦截与引导登录冲突**：`OnboardingLoginView` 对齐 `ContentBlocker.hasAuthConflict()`，开启轻量追踪器拦截后仍可正常创建新空间；并在提交保存时同步写入 `lastAppliedNode` 快照，取消引导时自动恢复原活动空间的本地 Core。
- **修复编辑空间竞态与锚定残留**：`CreateSpaceView` 更换 AI 时改为先完成 `changeAI` 数据清理后再 `switchTo`；更换节点时自动清空旧 `pinnedExitIP` / `pinnedExitCountry` 并更新 `lastAppliedNode`。
- **修复内核启停并发撕裂**：`CoreManager` 引入 `coreOperationEpoch` 代际校验，防止 `stopCore` / `stopSpaceCore` 与挂起中的 `startCore` 产生状态撕裂。
- **修复浏览器代际与降级绕过隐患**：`BrowserState` 新增 `proxyAttemptGeneration` 隔离后台快检任务与「重新打开代理」；HTTP 降级拦截改为按 `host + path` 去重；去追踪参数重写请求保留 `Accept-Language` 对齐；`WebContent` 进程终止先校验/恢复代理再重载；定期清理 `KairoDownloads` 过期临时文件。
- **底层门禁与认证体验优化**：`WebViewFactory.makeWebView` 增加 `space.proxyEnabled` 底层硬校验；冷启动应用锁不可用时去重失败计数；设置页开启应用锁前预检设备认证能力并即时核验；清理 `SettingsView` 多余环境注入、`SubscriptionStore.directNodes` 与 `SpacesView` 死分支。
- **版本号更新**：应用版本 0.7.6 / Build 76。

## v0.7.5 (2026-12-05) — 核心问题修复与安全架构加固

- **Face ID 生物识别优先认证**：`SystemAuthEvaluator` 优先调用 `.deviceOwnerAuthenticationWithBiometrics` 弹出面容 ID，仅在生物识别不可用、未录入、被锁定或用户主动选择回退时才使用系统设备密码；用户取消或验证失败严格保持 Fail-Closed，绝不误解锁。
- **外部系统 VPN 谨慎检测**：`ProxyManager.detectExternalVPN()` 结合 `CFNetworkCopySystemProxySettings`、`getifaddrs()` 活跃隧道接口与全局代理设置，严格区分「未发现外部 VPN」「疑似存在外部 VPN」「检测信息不足，无法确认」，明确披露 iOS 沙盒与 iCloud 专用代理等边界限制。
- **长时静默代理恢复与「重新打开代理」真修复**：`SpaceStore.recoverProxy(for:subscriptionStore:)` 提供并发去重的独立空间恢复入口；修复 `BrowserView`「重新打开代理」仅切换开关而不触发重建的问题，并支持 `lastAppliedNode` 本地快照兜底与前台恢复自动探测重载。
- **分项安全与网络诊断重构**：`SecurityCheckView` 主面板拆分为 7 项独立状态（Face ID/设备认证、外部 VPN、本地 Core、代理节点、代理出口、WebKit 绑定、当前空间配置），展示状态徽章、失败原因、检查时间与真实可执行的修复入口。
- **多空间隔离与并发保护**：修复与恢复单一空间时绝不触碰其他空间的 `WKWebsiteDataStore`、Cookie、登录态与指纹；任何恢复失败保持空间离线（绝不直连）。
- **版本号更新**：应用版本 0.7.5 / Build 75。

## v0.7.4 (2026-12-05) — 悬浮球交互修复与订阅下载加固
- **悬浮球边界与拖动重做**（`ContentView.swift` / `FloatingOrbLayout.swift`）：从右上角 HStack + offset 改为基于实际控件尺寸的 GeometryReader 定位；按控件完整宽高计算边界，左右边缘均保留 12 pt 安全间距，左侧不再被错误的固定 140 pt 偏移限制；拖动使用同时手势，不再以高优先级手势抢占 Menu 点按；拖动跟手且无动画延迟，松手后自动吸附到最近的左右边缘，位置继续通过 AppStorage 保存。
- **悬浮球边界单元测试**（`KairoTests.swift`）：新增左右边界、完整控件不裁切和垂直边界测试。
- **订阅下载过程大小限制**（`ProxyManager.swift`）：保留临时文件下载以避免在主线程逐字节拼接大 Data，但新增 `URLSessionDownloadDelegate` 实时监控已写入字节；超过 10 MiB 立即取消下载任务；完成后再次检查实际文件大小；保留 HTTPS、同主机 HTTPS 重定向、无 Cookie、无缓存和状态码校验；对 Content-Length 只做提前拒绝，不把它作为唯一限制依据。
- **订阅体积边界测试**（`KairoTests.swift`）：覆盖空响应、1 byte、恰好 10 MiB 和超过 10 MiB 的边界。
- **版本号更新**：应用版本 0.7.4 / Build 74。

### v0.7.4 后续功能方向（本版本不冒进合入）
- 临时空间：独立数据仓库、退出时清理、可选设备认证；必须先完成删除/崩溃恢复测试。
- 站点级 Shields：按站点控制追踪器拦截、HTTPS 升级和权限提示，提供一键临时放行与恢复。
- 命令面板 / 液态玻璃扇形快捷菜单：从 GlassFan 的 press-drag-release 交互获得灵感，优先解决单手操作效率，不直接复制实现。
- 空间关系：研究 Crest Sub-Spaces 的共享登录态模型，但必须保持默认完全隔离，用户显式创建共享组才允许共享数据。

## v0.7.3 (2026-12-03) — 最终数据安全与发布质量修复
- **P0 持久化顺序修复**（`SpaceStore.swift`）：`deleteSpaceOrThrow` / `deleteSpace` 与 `changeAIOrThrow` / `changeAI` 改为先通过 `saveOrThrow()` 持久化并支持内存回滚，确认落盘成功后再停止内核或清理 `WKWebsiteDataStore` 登录数据；`createSpace` / `commitSpace` / `updateSpace` / `setProxyEnabled` 写入失败亦回滚内存状态。
- **P0 代理节点快照回滚**（`Space.swift` / `SpaceStore.swift` / `SpaceBackupService.swift`）：为 `Space` 新增 `lastAppliedNode` 快照字段，并在备份导出中保持脱敏排除；`applyProxy` 失败时即使未传 `previousNode` 或订阅已刷新/删除，仍可精确恢复最后一次成功应用的真实旧节点。
- **P1 Fetch / SSE 彻底分账与 WS 生命周期修正**（`SwitchDiagnostics.swift` / `BrowserView.swift` / `SecurityCheckView.swift`）：新增独立 `FetchMetrics` 与 `SSEMetrics`，不再混用普通 `fetch` 与 `text/event-stream`；`WebSocket` 区分建连握手耗时（`tOpen - t0`）与建连后活跃持续时间（`Date.now() - tOpen`）。
- **P0 Keychain 密钥丢失防护**（`SecureFileStore.swift`）：读取加密文件或检测到磁盘已有加密配置（`spaces.json` / `subscriptions.json`）且 Keychain 密钥缺失时，抛出 `StoreError.keyMissing` 并锁定写入，绝不自动生成新密钥覆盖原有数据。
- **P1 HTTPS 严格模式子资源强化与边界说明**（`WebViewFactory.swift` / `SettingsView.swift`）：新增 `navigator.sendBeacon` 与 DOM `img`/`script`/`link`/`iframe`/`video`/`audio`/`source`/`form` 动态升级及 `MutationObserver` / `setAttribute` 拦截（排除回环地址），明确记录 WebKit 预解析器边界。
- **CI 与失败场景测试**（`.github/workflows/ios.yml` / `scripts/build-libbox.sh` / `Tests/KairoTests.swift`）：`Libbox.xcframework` 编译包含模拟器切片并在 GitHub Actions 中实际执行 `xcodebuild test`（`MuseSpacesTests`），补齐持久化失败不删登录数据、节点快照回滚、Keychain 密钥缺失与 Fetch/SSE/WS 计时测试。

## v0.7.2 (2026-12-03) — Final Hardening
- **P0 Fail-Closed 应用锁**（`MuseSpacesApp.swift`）：新增可测试 `AppLockController` 与 `AuthPolicyEvaluating`；设备认证不可用、验证失败、用户取消或多次失败均保持锁定并提示重试，支持系统设备密码回退，切入后台立即重新锁定，关闭应用锁后正常解锁。
- **P0 可靠配置持久化**（`SpaceStore.swift` / `SubscriptionStore.swift` / `SecureFileStore.swift`）：新增 `ioQueue` 串行 I/O、`saveOrThrow()` 错误传播与 `persistenceLocked` 保护；解密失败绝不覆盖旧配置或静默创建空列表，写入失败时回滚内存状态并向上报告，绝不回退明文保存。
- **P0 全入口代理切换事务回滚**（`SpaceStore.swift` / `SubscriptionsView.swift` / `SecurityCheckView.swift`）：`SubscriptionsView` 切换节点统一传入 `previousNode`；完整支持活动空间与非活动空间在 `.local` / `.http` / `.socks5` / `.none` 间的失败回滚，旧节点亦无法恢复时强制离线，绝不直连或清理 Cookie/指纹。
- **P1 聊天传输分通道诊断与深度脱敏**（`SwitchDiagnostics.swift` / `BrowserView.swift` / `SecurityCheckView.swift`）：彻底分离 `SSEMetrics`、`XHRMetrics`、`WebSocketMetrics`（新增 `sse_cancel` / `xhr_cancel` 与 WS 连接时长/closeCode），严禁将 WS 101 握手混同为 HTTP 响应头或 AI 回复成功，增加 `attachedWebView === message.webView` 防旧页污染校验；日志与导出均剥离内嵌 URL Query/Fragment、`user:pass@`、`Bearer`、API Key 与常见凭证参数。
- **P1 代理 TLS 安全确认**（`ProxyManager.swift` / `SingBoxConfig.swift` / `SubscriptionsView.swift`）：默认严格校验代理服务器 TLS 证书；订阅标记 `skipCertVerify` 时新增 `allowInsecureConfirmed` 显式风险提示与二次确认，明确区分代理链路 TLS 与目标网站端到端 HTTPS 校验。
- **P1 全站 HTTPS 防护增强**（`WebViewFactory.swift` / `BrowserView.swift`）：在主框架 `http://` 升级基础上，启用 `httpsOnly` 时注入 CSP `upgrade-insecure-requests` 与 `fetch`/`XHR`/`WebSocket` 明文升级脚本（排除 `localhost` / `127.0.0.1`），并如实记录 WKWebView 预解析边界。
- **P2 本地数据保护审计与设置页重构**（`SecureFileStore.swift` / `SettingsView.swift`）：保留 `completeFileProtectionUntilFirstUserAuthentication` + `AfterFirstUnlockThisDeviceOnly` 避免锁屏/后台恢复数据不可用；将「安全」与「诊断与配置备份」重构为独立可点击子页面。
- **回归测试扩展**（`Tests/KairoTests.swift`）：新增 Fail-Closed 应用锁、持久化失败不覆盖、非活动空间回滚、XHR/WS 分通道与深度脱敏、代理 TLS 默认校验与 HTTPS 升级脚本测试。

## v0.7.1 (2026-12-03)
- **P0 完整代理事务回滚**（`SpaceStore` / `CoreManager` / `SecurityCheckView`）：`applyProxy` 失败时自动恢复旧空间配置与旧内核节点并重新验证；若旧节点恢复也失败，则强制保持离线（绝不直连）。
- **P0 五阶段快速恢复状态机**（`BrowserView` / `CoreManager`）：将单一 `proxyReady` 拆分为 `coreReady`、`localProxyReady`、`exitVerified`、`pageReady`、`chatTransportReady`；节点验证缓存增加 5 分钟 TTL、出口 IP 一致性校验与 `NWPathMonitor` 网络变化自动失效；快速恢复校验失败立即断开并清空数据仓库代理配置。
- **P1 完整聊天传输分阶段诊断**（`SwitchDiagnostics` / `BrowserView` / `SecurityCheckView`）：诚实区分并记录请求开始（`fetch_start` / `xhr_start` / `ws_start`）、响应头到达（`fetch_headers` / `xhr_headers`）、SSE 首块（`sse_first_chunk`）、SSE 完整结束（`sse_end`）、SSE 异常（`sse_error`）、WebSocket 建立/关闭/异常（`ws_open` / `ws_close` / `ws_error`）与 XHR 兼容链路，不读取任何请求/响应体或敏感凭证。
- **P1 代理热复用归一化**（`ProxyManager`）：`ProxyNode.endpointSignature` 归一化 `wsPath`/`sni`/`utlsFingerprint` 等价默认值，确保订阅刷新与同节点跨空间切换稳定热复用。
- **P1 真实空间切换集成测试**（`Tests/KairoTests.swift`）：新增 `SpaceStore.switchTo`、`WKWebsiteDataStore` Cookie 隔离、WebView 重建保留、`BrowserState.switchGeneration` 竞态防护与 `applyProxy` 事务回滚测试。
- **P2 文档整理**：统一当前版本为 `v0.7.1`，补充 `CHANGELOG.md`，明确区分历史记录与当前实现。

## v0.7.0
- 统一本地内核监听端口为 `CoreManager.spacePort`（`18001`），新增 `CoreManager.CoreState` 状态机与 `keepAliveGeneration` 防重入。
- 新增 `SwitchDiagnostics` 脱敏诊断、`FingerprintAudit` 能力分层与自检对比、`ContentBlocker` 可选安全拦截器、`SpaceBackupService` 配置备份及 `MuseSpacesTests` 目标。

## v0.6.9 及历史版本（v0.3.x）
- 历史迭代详情保留于 `docs/ARCHITECTURE.md`、`docs/CORE.md`、`docs/PROXY.md` 与 `docs/SECURITY_REVIEW_v0.3.17.md`。
