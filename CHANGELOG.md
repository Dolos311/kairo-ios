# Changelog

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
