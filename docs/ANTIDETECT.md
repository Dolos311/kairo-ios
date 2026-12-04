# 防检测：做到哪、做不到哪

Ling 2026-12-03 问：代理在浏览器里安不安全，怎么不被发现、更安全。

## 结论先说

代理在浏览器里**相对安全，当且仅当所有东西都对得上**：出口 IP 像住宅/手机、
浏览器是真 iPhone 的 WebKit、指纹（时区、语言、屏幕、显卡）和 IP 的国家、
和真机硬件都互相吻合。最危险的不是“用了代理”，而是**对不上**——一个互相矛盾的
值（德国 IP + UTC 时区，或一个真机造不出来的 iPhone 型号）比 plain 的真机更可疑。

## 对方怎么发现代理（按威胁从大到小）

分两个对手：**目标网站 / 反机器人**（看到出口 IP + 浏览器的 TLS + JS 指纹）和
**网络观察者 / 墙**（看到外层握手，只有这里 AnyTLS 和 VLESS+Reality 的区别才重要）。

1. **IP 声誉 + 滥用历史 + 共享**：机房 IP 一眼被标；真住宅“家宽”很难标；
   手机/CGNAT 最难封。订阅里的“家宽”+ 移动优化节点是最大的一张牌。
2. **TLS JA4 + HTTP/2 和声称的浏览器对不上**：CONNECT / SOCKS 隧道时，
   目标网站看到的是 WebKit 自己的 ClientHello（真 Safari 家族的 JA4），不是代理协议的 TLS。
3. **Canvas / WebGL / 音频硬件指纹**：真硬件，改字符串、留真像素是自相矛盾；
   Cloudflare Turnstile 从 2026 年 5 月起会直接拒绝隐藏/随机化 WebGL 渲染器的浏览器。
4. **跨信号一致性**（时区/语言 vs IP、平台 vs 触控/GPU、屏幕 vs 机型）：
   固定一致的指纹 + 注入解决软值。语言必须跟 IP 国家/指纹走，不是设备语言。
5. **DNS / WebRTC / IPv6 泄漏**（漏一次就暴露真 IP）：DNS 走代理 + 失败就离线 +
   prefetch 剥离 + GPC，基本堵住了；WebRTC / WebTransport / WebAuthn 靠注入堵（部分）。
   代理只走 IPv4、手机有 IPv6 时，直连 v6 的流量可能漏——每个空间要验。
6. **行为 / 自动化**：真人用真机本来就是安全的（`navigator.webdriver` 不存在，
   没有 CDP）。不要伪造鼠标移动——人工合成的轨迹本身就能被认出来。
7. **外层代理协议 vs 墙**：AnyTLS 和 VLESS+Reality+Vision 是对的工具，
   但填充是有上限的（USENIX Security 2024）。**原则上做不到完全不可检测**。

## 我们抄了谁（只列真正用到的，完整说明见 docs/CREDITS.md）

apify/fingerprint-suite（注入引擎）、daijro/camoufox 与 camoucore（一致性规则）、
brave/brave-core（farbling 扰动）、berstend/puppeteer-extra（只抄手法不抄值）、
Psylo（WebTransport + WebAuthn + WebRTC 默认关）、OnionBrowser（Lockdown 思路）、
Tor / Mullvad Browser、XTLS/Xray-core、SagerNet/sing-box（Reality、AnyTLS）。

## 铁律

**从真机出发取指纹，固定到每个空间，绝不凭空编一个硬件造不出来的型号。**
逐项随机拼的指纹，每一项都有可能落在真机集群之外。
不匹配的强度排序（最强在前）：WebGL 渲染器 vs 声称的操作系统/GPU >
TLS JA4 vs UA/平台 > UA/平台/maxTouchPoints/Client Hints 互相之间 >
时区 vs IP 地理位置 > 语言 vs IP 国家 > 屏幕/视口/DPR/核心数/内存 vs 声称的机型 >
音频/字体 vs 声称的操作系统。

## 注入的边界（诚实地记）

- **Workers / Worklets 里注不进去**（WKWebView 公开 API 的硬限制）——结构性的缺口。
- **同一台手机上，所有空间的硬件指纹是一样的**（Canvas / WebGL / 音频）。
  空间之间隔离的是 Cookie / 存储 / IP，不是硬件身份。
- **IP 历史/共享是机场的**：被标过的住宅 IP 还是被标，一个节点跨空间共用会把空间连起来。
- **TLS-in-TLS / 外层协议指纹**是有上限、不是能彻底解决的。
- **账号层面的关联**会压过一切网络技巧。
- **JS 注入本身就是一个信号**——被改过的 getter、不原生的 `toString`、Worker 和主线程不一致。
  所以姿态是“像一个普通用户”，不是“像一个拼命想不被看见的硬化浏览器”。

## 三个 WebKit 代理绕过漏洞（Mysk，2026-08-04）

都绕过 `WKWebsiteDataStore.proxyConfigurations`。系统级 VPN（TUN）不受影响。

| 漏洞 | 从哪版起 | 漏什么 |
|---|---|---|
| DNS 预取（`<link rel="dns-prefetch">`） | iOS 26.0 | 域名用设备 DNS 解析 |
| WebAuthn 相关源请求 | iOS 18.0 | 系统凭证服务直接请求 `https://<rpId>/.well-known/webauthn` |
| WebTransport | iOS 26.4 | 直接走 HTTP/3 over QUIC，从不走会话代理 |

Psylo 1.3.1 的做法：拦 dns-prefetch、默认关 WebTransport 和 WebAuthn，按空间可开。
我们的做法：dns-prefetch 靠注入脚本剥离（尽力而为，公开 API 里没有真开关）；
WebTransport / WebAuthn 靠 JS 垫片（删掉 + 拒绝）；Lockdown 模式是以后做的强选项。
注意：苹果在 iOS 26.6.1 里修了这些漏洞，**但只修了 Safari / iCloud 专用代理**
（CVE-2026-65352、CVE-2026-65355），修复不延伸到用同一套 API 的其他浏览器。
**不要以为升了系统就修好了 Kairo。**

## 自查与验收（CreepJS 21 项 + FingerprintJS 熵源，v0.3.11）

每次改完防检测的东西、或者 iOS 大版本更新后，都在空间里点菜单 → 安全检测
（leaks.psylo.app），再看 browserleaks.com。只用 CreepJS 官方测试页，别的域名是蜜罐。

- **已覆盖**：WebGL（厂商/渲染器）、屏幕、时区（Intl + Date，夏令时也对）、
  时区与代理国家一致才放行、Navigator（UA/平台/语言）、hardwareConcurrency、
  maxTouchPoints（固定 5）、window.name（清掉并锁成空串）、
  WebRTC / WebTransport / WebAuthn（默认堵死）。
- **未做，已知缺口**：Canvas、音频、字体、声音列表、Math、DomRect、SVG、
  Emoji、HDR、色域、`audio_base_latency`、`font_preferences`。
  下一步按 Brave 的 farbling 模型做轻扰动，同一个身份每次都一样。
- **已知会被识破**：删东西本身就是信号——WebRTC/WebTransport/WebAuthn 是删掉的，
  CreepJS 的 lie-detection 会标出来；下一步改成每空间种子的“小谎言”加扰。

## v0.7.0 指纹能力边界

- 可靠控制：`customUserAgent`、主文档与子帧 `Navigator`/`Screen`/`Date`/`Intl`/
  `WebGL`、WebRTC/WebTransport/WebAuthn 阻断、可选 `WKContentRuleList`。
- 系统硬边界：`Worker`/`SharedWorker`/`ServiceWorker` 线程无法由公开
  `WKWebView` API 注入 `WKUserScript`；子资源 HTTP `Accept-Language`
  与底层 TLS 指纹由 WebKit 原生决定。
