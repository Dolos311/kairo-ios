# 每空间代理：订阅导入，不走系统 TUN

> 订阅导入的位置：只在设置 → 代理订阅里导入（`SubscriptionStore`，App 这一层）。
> 新建空间时直接从订阅里挑节点，不用每个空间自己再导一次。
> 解析在 `SubscriptionParser.swift`：Clash YAML、sing-box JSON、base64 节点列表。
> 别的项目是怎么做的，见 `docs/CREDITS.md` 的调研资料。

## 机制（已验证，不是假设）

- **iOS 17+**：`WKWebsiteDataStore.proxyConfigurations` 是公开 API。
  每个空间已经有自己的 `WKWebsiteDataStore(forIdentifier:)`，
  所以每个空间在自己的数据仓库上配自己的代理。
  HTTP CONNECT 用 `ProxyConfiguration(httpCONNECTProxy:tlsOptions:)`，
  SOCKS5 用 `ProxyConfiguration(socksv5Proxy:)`，凭证用 `applyCredential`。
- **每空间本地桥**（ldjx7 原版 `proxy_bridge.rs` 的做法）：每个账号一个本地监听
  （127.0.0.1）；一个节点按账号 UUID 的哈希固定给一个空间，2 次失败后才切换，
  切换后 60 秒冷却——节点一失败就换，出口 IP 会在会话中途变掉。
- **不需要系统 TUN**：每空间 TUN / Packet Tunnel 需要 `packet-tunnel-provider`
  权限，免费自签名给不了。我们是浏览器，不是系统 VPN，每空间代理就是正确的范围：
  只有这个 App 的 WebView 走空间的节点，别的 App 完全不动。

## 订阅导入

1. 只在设置 → 代理订阅里粘贴订阅链接。**只接受 HTTPS**——http:// 的订阅直接拒绝，
   因为链接里带 token。
2. 拉一次、解析、加密存（Keychain + AES-GCM）。订阅链接是秘密：
   不记日志、不上传、不跟 Cookie 一起同步。
3. 自动更新（默认 12 小时）：打开 App 时超过 12 小时没更新就悄悄拉一次；
   失败不清空旧节点，旧节点继续用。设置里也有“全部刷新”。
4. 分配之前先测速；一个空间固定一个节点，不跳。
5. **导入要数得清，不能悄悄丢节点**：解析器会 Clash 流式写法，也认 AnyTLS；
   认出来但用不上的节点记在订阅的 `skipped` 里，导入时写“导入 N 个节点，
   跳过 M 个”，订阅详情里列出名字和原因。有些机场把订阅信息
   （剩余流量 / 套餐到期 / 官网）也写成“节点”，按 label 前缀过滤，
   原因“订阅信息，不是节点”。
6. **新建空间先校验**：点“创建并进入”之前，`SpaceValidator` 先跑三步——
   指纹一致性、节点连通（走内核的完整路径）、AI 首页可达。
   全通过才创建并进浏览器；哪一步不过，写清原因，停在表单里。

## 哪些节点要内核，哪些不要

- **不要内核**：plain HTTP CONNECT 和 SOCKS5 节点，数据仓库直接指过去。
- **要进程内内核**（v0.3 已做完）：VMess / VLESS / Trojan / Shadowsocks / **AnyTLS**。
  内核是 sing-box 的 libbox，跑在 App 进程里，监听每空间本地端口（127.0.0.1:18001）。
  iOS 不能像 macOS 那样起一个 mihomo 子进程。这样的节点绝不悄悄降级成直连。
  完整说明见 `docs/CORE.md`。
- **还不支持**：Hysteria / TUIC / QUIC 传输 / XHTTP。这些节点解析得出来，
  但健康检查会失败、保持离线，绝不直连。VLESS Reality 是支持的
  （见 `docs/CORE.md` 的版本补丁）。

## TUN 还是每空间代理

| | 每空间代理（这个 App） | 系统 TUN / Packet Tunnel |
|---|---|---|
| 范围 | 只这个 App 的 WebView，按空间分 | 全设备，所有 App |
| iOS 权限 | 无——公开 `proxyConfigurations` API | `packet-tunnel-provider`，要带权限的证书 |
| 同时开几个空间 | 一次一个空间；每个数据仓库各存各的配置 | 一次一个隧道 |
| 别的 App 泄漏？ | 不会——它们根本不碰代理 | 全走隧道 |
| 签名 | 任何自签名都能用 | 要带权限的证书才行 |

## 安全清单（发版前必须全过）

- 代理默认是关的：`Space.proxyEnabled` 默认 false，没选节点就是关的；
  关了这个空间就离线，不会直连。换空间、开关代理时，浏览器按代理签名重新配代理、重建 WebView。
- Fail-closed：没代理，或健康检查失败，就是离线。WebView 绝不用
  `proxyConfigurations = []` 创建。`failover_allowed = false`。
- DNS 走代理：HTTP CONNECT 把 DNS 隧道给代理；SOCKS5 用远端 DNS。浏览 final 是
  proxy-dns（DoH 1.1.1.1），所有浏览域名都走代理 DoH。节点到不了 DoH 就离线报错。
- WebRTC 永远堵死——本地 IP 泄漏会让代理白做。
- Psylo 的泄漏缓解（Mysk，2026-08）：DNS 预取（iOS 26）、WebAuthn 相关源请求
  （iOS 18）、WebTransport（iOS 26.4）都会绕过 `proxyConfigurations`。
  已做：dns-prefetch 在加载前删、动态加的也盯着删，再加 `x-dns-prefetch-control: off`；
  WebTransport / WebAuthn 靠注入堵死。苹果在 iOS 26.6.1 的 Safari 里修了，但修复
  不覆盖用同一接口的其他浏览器。每个空间都要在 `leaks.psylo.app` 上测一遍再说安全。
- 失败要看得见：健康检查和测速返回原因，不只返回一个 Bool。
- 指纹一致：节点国家、时区、语言、UA 必须按空间对得上。美国节点 + 上海时区比没代理更糟。
- 没有遥测、没有代理日志、日志和崩溃报告里不出现节点凭证。订阅 token 泄漏了就重新发链接。
- 一次只开一个空间。切换空间时先销毁旧 WebView 再建新的（已有的连接会保持旧路由）。

## 几个关键设计点（简述）

- **端口只有 18001**（v0.7.0 统一）：以前编辑保存用空间总数算端口、
  `applyProxy` 用真实下标算，两个任务各配一个端口，数据仓库可能指向一个没人监听的端口。
  现在统一绑定 18001，`proxySignature` 里包含端口，健康检查失败时恢复旧值。
- **校验和浏览器必须走同一条 DNS**：AI 首页域名和 Meta 登录/聊天域名
  （metaaivm.com、facebook.com、meta.com、fbcdn.net、instagram.com）强制走代理 DoH。
  登录不只用 muse.ai——聊天要连 metaaivm.com（wss），账号验证可能用
  facebook.com / meta.com / fbcdn.net，这些在国内走系统 DNS 会被污染，而且换节点也没用。
  “无法连接”是网络层错误；Meta 的政策拦截（等候名单“这个国家还没上线”、账号断开）
  都渲染成能读的页面，不是“无法连接”。中国不在上线国家，日本是——能打开页面 ≠ 能登录使用。
- **WebKit 连接池复用 bug**：`proxyConfigurations` 改了之后，WebKit 复用旧的连接池，
  新请求绕过新代理走老路（Safari Technology Preview 256 才修，正式版 iOS 还没有）。
  只重建 WebView 不够；每次建 WebView 用新的 `WKProcessPool` 也不行——新 processPool
  会让 WebKit 换一个数据仓库实例，代理配不到 WebView 真正用的实例上。
  现在的做法：在 `makeUIView` 里直接对 `webView.configuration.websiteDataStore`
  再配一次代理，配完读回来验证，空的就显示错误页、拒绝加载，绝不直连。
- **测速和校验共用一个测速服务**：加互斥锁（`CoreManager.withTestService`），
  校验把“测速 + 首页检查”整段包进来，`testAll` 不能在校验中途把服务重载成别的节点。

## v0.7.0 / v0.7.1

- 系统 VPN（`utun`/`ipsec`/`ppp`）检测仅作风险提示与诊断展示，不绕过或修改系统网络栈。
- 失败的代理配置会在事务层回滚至上一个可用状态，绝不静默降级为直连。
- 快速恢复仅在缓存有效期内生效；后台出口 IP 检查失败、地区拦截或 IP 漂移时
  立即失效缓存、停止内核并清空数据仓库代理配置。
