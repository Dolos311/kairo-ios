# 进程内内核：libbox（sing-box）

> 订阅里的 VMess / VLESS / Trojan / SS / AnyTLS 节点现在能用了。
> 内核是 sing-box 的 libbox，跑在 App 进程里——不是系统 VPN，
> 不是隧道扩展，别的 App 完全碰不到。

## 库与接法

- **库**：`SagerNet/sing-box` v1.14.7 的 `experimental/libbox`，
  CI 里用 gomobile 编成 `Libbox.xcframework`
  （`scripts/build-libbox.sh`，只编真机 arm64 片，tags 只留
  `with_utls,with_clash_api`，再加 `-ldflags "-s -w"` 去符号表），
  按版本缓存。
- **接法**：照抄官方 iOS 客户端 SagerNet/sing-box-for-apple（SFI）
  的做法，但只取它主进程里跑内核的那部分——SFI 是给
  PacketTunnelProvider 扩展用的（开 TUN、配系统网络），我们不要隧道，
  所以 `CorePlatformInterface` 是它的精简版：只留网络变化监听
  （NWPathMonitor）和接口列表。
- **启动**：`CoreManager`——`LibboxSetup` 一次 → `LibboxNewCommandServer`
  → 直接 `startOrReloadService(配置 JSON)`。换节点、换空间不用重建服务，
  重载配置就行。一个进程里最多两个服务：一个给当前空间，一个给测速。
- **浏览器怎么连上**：空间的代理指到自己的本地端口
  （`127.0.0.1:18001`），`ProxyManager.apply` 先起内核、再配代理、
  再做健康检查——内核起不来、节点不通，都是离线。
- **关**：代理关了、空间删了，`CoreManager.stopCore` 把服务关掉。

## 四条铁律（都是真机上付过学费的）

1. **绝不调 `Start()`**。`Start()` 绑的 `command.sock` 只给外部控制用的
   gRPC 服务（CommandClient），我们内核跑在主进程里从来不用它。
   绑它还会踩两个坑：Unix socket 路径不能超过 104 字节，
   iOS 沙盒也不让主进程在容器根目录 bind。`StartOrReloadService`
   根本不碰那个 listener，`Close()` 对没起过的 listener 也是 nil 安全的。
   basePath 回到 Application Support/Libbox，只放配置快照。
2. **options 绝不传 nil**。`startOrReloadService(config, options: nil)`——
   Go 那边一上来就读 `options.AutoRedirect`，连个判空都没有，
   空指针 panic，进程当场死（SIGSEGV），Swift 的 try/catch 根本拦不住。
   永远传 `LibboxOverrideOptions()`。
3. **绝不在主线程调 `startOrReloadService`**。内核启动时会调平台接口的
   网络监听，那里面有个信号量，要等首个网络回调才放行；在主线程上等，
   20 秒就被系统看门狗杀掉。走 `coreQueue` 后台串行队列，主线程只等结果。
4. **两个服务各写各的缓存文件**。cache-file 是 sing-box 的 bbolt 数据库，
   默认叫 `cache.db`，放在共用的 workingPath 下，打开要拿文件锁；
   两个 CommandServer 共用一个 workingPath 就抢同一把锁，
   后起的等满 10 秒报 `initialize cache-file: timeout`。
   修法：空间和测速配置各写各的 `experimental.cache_file.path`
   （`cache-space.db` / `cache-test.db`）。启动失败报这个错时，
   删掉这台服务自己的缓存文件再重试一次；关服务要等关完再开新服务。

## 配置

`SingBoxConfig` 按订阅节点现场生成：mixed 入站（127.0.0.1:本地端口）
+ 一个出站（节点）+ direct 出站 + DNS + 追踪拦截规则。

- **DNS 要分开**：浏览配置的 final 是 proxy-dns（DoH 1.1.1.1），
  浏览域名解析不泄露；测速配置的 final 是 local-dns（系统解析器）。
  AI 首页域名和 Meta 登录/聊天域名强制走代理 DoH；节点服务器自己的域名
  必须用本地 DNS 解析（没连上代理之前，解析它不能过代理）。
  local-dns 不能写 `"detour": "direct"`——direct 出站是空的，
  sing-box 启动 DNS 时直接报 fatal，而且 `sing-box check` 验不出来。
- **配置格式**：sing-box 1.14 删了老格式的 DNS 服务器写法，
  必须用带 `type` 的新格式。**新配置每次改完都要验两遍**：
  `sing-box check` 只能验格式，还要跑一次 `sing-box run`
  （起起来、请求穿一次代理、确认不退出）。
- **支持的出站**：vmess、vless、trojan、ss、**anytls**
  （TLS 代理协议，防 TLS-in-TLS 指纹，sing-box 1.11+ 原生出站）。
  订阅里写了 `skip-cert-verify` 的节点，TLS 里带上 `insecure: true`。
- **追踪拦截**：追踪 / 广告域名在路由层直接拒掉
  （`domain_suffix` + `action: reject`），清单是 EasyList / AdGuard /
  hagezi 里最常见的几十个。
- **ATS**：`NSAllowsArbitraryLoadsInWebContent` +
  `NSAllowsLocalNetworking`——浏览器本来就要能打开用户输入的
  http:// 网址；测速探针也优先走 HTTPS，明文只是兜底。

## 测速

协议节点测的是**内核自己的 urltest**（小火箭 / Clash / SFI / Hiddify /
v2rayNG 那一套）：

1. 先 TCP 探活 3 秒（v2rayNG 的做法）：连不上直接标死，不启动内核。
2. 活的节点重载测速服务（固定 18100 端口），走 Clash API
   `GET /proxies/proxy/delay?url=...&timeout=10000`
   （测速配置里加 `experimental.clash_api`，本机回环 18101 口，
   不设密码，只有本 App 能连到）。内核发一个 HEAD 请求
   （`https://detectportal.firefox.com/success.txt`）穿节点出去；
   重载后轮询等 Clash API 监听口起来（每 0.3 秒一次，最多约 3.6 秒）。
3. Clash API 连不上才退回 URLSession 探针（兜底，不是主路）。

**显示的数字是 TCP 直连延迟**（约 1 个 RTT，和 Shadowrocket 同一个口径），
/delay 只判断节点能不能用。/delay 本身测的是 TCP + 完整代理握手 + TLS + HEAD，
约 3–4 个 RTT，绝对值会是 Shadowrocket 的约 2–4 倍——比快慢是对的，绝对值别直接对。

测全部节点时，先并行 TCP 探活筛死节点，再串行走内核测活的
（共用一个测速服务，并行会互相换配置）。HTTP / SOCKS5 节点是
TCP 直连节点服务器测，可以并行。失败要写得出原因，直接显示在节点旁边。

校验不再能锁死浏览器：指纹过了、只是节点 / 首页不通时，
校验区里多一个“仍要进入浏览器”——节点真死了里面会显示离线，
不会悄悄直连。指纹没过没有这个口。

## 订阅信息不是节点

有些机场把订阅信息也写成一条条“节点”：剩余流量、距离下次重置、套餐到期、
官网——全指向同一个服务器，却以独立节点出现。解析器按 label 前缀过滤
（剩余流量 / 距离下次重置 / 套餐到期 / 官网 / 到期时间 / 有效期 / 流量剩余），
记进 skipped，原因“订阅信息，不是节点”，订阅详情里能看到。
已导入的旧订阅要手动“全部刷新”（或等 12 小时自动更新）才会消失。

## VLESS Reality 与版本补丁

订阅里的 VLESS 节点很多是 Reality（握手看起来和正常网站一样）。
解析和配置都认 Reality：vless:// 链接的 `pbk` / `sid` / `fp`，
Clash 的 `reality-opts` + `client-fingerprint`，
sing-box JSON 的 `tls.reality` / `tls.utls`。
配置里 Reality 节点带 `utls`（指纹默认 chrome）+ `reality`（公钥 + 短 ID）。

一个坑：sing-box 1.14.7 把 Reality 客户端版本号写死成 1.8.2，
新版 Xray 服务器（minClientVer）会直接拒掉低版本客户端。
修法是 `patches/reality-xray.patch`：会话 ID 版本改报 26.10.17
（Hiddify 同款），认证密钥兜底用混合 share 里的 MlkemEcdhe，
构建时克隆 sing-box 后自动贴上。版本号在会话 ID 里是加密的，
抓包看不到，只能靠代码核对 + 真机验证；ML-KEM 密钥本身是发的
（ClientHello 里 X25519MLKEM768 排第一），不是它的问题。

**uTLS 指纹要归一化**：uTLS 指纹是封闭枚举（15 个值），订阅里写了
枚举外的值，整个配置会被拒。`tlsObject` 里归一化，未知值回落 chrome。

## 传输：sing-box 1.14 只有 5 种，没有 XHTTP

枚举是 http、ws、quic、grpc、httpupgrade——**没有 XHTTP**。
ws / grpc / http（h2）/ httpupgrade 支持；quic 有枚举、但跑不起来，
QUIC 传输要编译参数 `with_quic`，我们的 libbox 没开。
订阅里写了 xhttp / splithttp / kcp / quic 的节点，导入时就记为跳过、
写明原因；已导入的这种节点，`transportObject` 直接抛错，不再悄悄走 TCP 兜底。

## 指纹注入

只改 UA 是不够的——页面里读到的时区、语言、屏幕、WebGL
还是真机的值，和空间身份对不上。现在一个 WKUserScript
（document start，全帧）把页面能读到的全改成空间固定指纹里的值。
改的：navigator、screen、WebGL（只改厂商和渲染器两个字符串）、
Intl + Date（时区按日期现算，夏令时自动对上）。
堵死的：WebRTC（会泄真实 IP）、WebTransport、WebAuthn。
不改的：innerWidth / devicePixelRatio、deviceMemory / userAgentData、
不声称非 Apple 显卡、不定义 `window.chrome`。机型只从屏幕吻合的原型里挑。
本地用 node 验过 32 项全过。菜单里有“安全检测”，在这个空间自己的浏览器里
打开 leaks.psylo.app 自查。

诚实地记：Workers / Worklets 里注不进去（WKWebView 公开 API 的硬限制）；
同机多空间的硬件指纹本来就是一样的，跨空间隔离的是 Cookie / 存储 / IP，
不是硬件身份。

## 失败要说得出在哪一步

每个步骤都包一层 `CoreError`（初始化 / 创建 / 启动 / 加载配置），
再把底层那句话原样带上；健康检查也一样，超时、拒连、找不到节点，
各有各的说法。界面上直接显示给用户看，别让用户靠猜。

## 安全清单

- 失败就离线：内核起不来、配置错了、节点连不上，空间就是离线。
- DNS 走代理：浏览器的域名解析由内核做，不走本机 DNS。
  （出站服务器自己的域名必须用本地 DNS 解析，那是连代理之前的事。）
- 一个空间一个内核、一个本地端口、一个数据仓库，空间之间不串。
- 节点密码、UUID 只存在本地加密的 subscriptions.json，不上传、不记日志。
- 内核日志只打 warn 级，不记节点凭证。
- 指纹注入：页面里读到的时区、语言、屏幕、WebGL 全是空间固定指纹里的值；
  WebRTC / WebTransport / WebAuthn 默认堵死。
- 本地验证的边界要诚实写下来：沙箱的网关会拦截盒子自己的 HTTP 客户端，
  “穿真节点测出一个真实毫秒数”在本地验不了，要在真机上用真节点确认。

## 还没做的事

- Hysteria2 / TUIC 出站（要 QUIC 传输的订阅字段，编内核时把 `with_quic`
  加回来；WireGuard 出站同理）。加回之后 QUIC 传输的 VLESS 节点也能跑，
  现在解析器在导入时就跳过它们，加回 tag 后要把 quic 放回 `supportedNetworks`。
- 内核的流量统计（每个空间用了多少）。
- 拦截规则订阅更新：现在黑名单是写死的几十个域名，以后跟着
  AdGuard / EasyList / hagezi 的订阅更新。

## v0.7.0 / v0.7.1

- `CoreManager` 状态机：`stopped`、`preparing`、`starting`、`running`、
  `reloading`、`stopping`、`failed(String)`。
- 跨空间热复用依据 `ProxyNode.endpointSignature`（忽略随机 UUID 与测速延迟），
  同节点切换零冷启。
- 切换到不同节点前自动清理 `cache-space.db`，防止旧节点 DNS 缓存污染；
  `proxy-dns` 配置主备 `1.1.1.1` / `1.0.0.1`。
- 节点验证缓存 5 分钟 TTL、出口 IP 匹配与 `NWPathMonitor` 网络变化自动失效。
