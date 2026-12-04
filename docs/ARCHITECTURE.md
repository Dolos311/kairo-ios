# 架构 — Kairo iOS

## 定义

Kairo 是浏览器，不是群聊。一个空间 = 一个人 = 一个 AI 的完整浏览器。
最轻 + 最安全，切换要快，iOS 26 + 液态玻璃。

不只 Muse：Muse、ChatGPT、Claude、Grok，或者用户自己填的网址，
哪个 AI 都是一个网页，登录官网就能聊。

## 界面语言和浏览器语言是两回事

- **App 界面是中文**：按钮、设置、致谢、报错提示全是中文。
- **浏览器是英文**：每个空间的指纹固定为 en-US（语言、时区、UA），
  这是防指纹关联需要的。界面改成中文不影响浏览器，
  浏览器改成中文反而会让指纹和节点国家对不上。

## 主界面：网页优先，只留一个空间入口

- 一进来就是当前空间的完整浏览器，没有地址栏、没有底部栏、没有标签栏。
- 右上角一个可拖动的玻璃胶囊（当前空间头像 + 名字），点开菜单：
  状态（彩点 + 延迟 + 国家）与安全检测、网页导航（返回、回到首页）、
  一键清理会话（只在会话出问题时出现）、切换空间、新建空间、设置。
- 代理和高级配置全部收纳到设置里，不进聊天页面。
- 没有空间时，左上角一个设置按钮（液态玻璃齿轮），页面中间是
  “没有空间”空状态 + “新建空间”按钮，不会卡在空白页上。
- 菜单里切空间 = 换一个人：旧 WebView 销毁，新空间从自己的
  `WKWebsiteDataStore` 建一个新 WebView。退出重进回到上次用的空间。

## 设置：全部主功能，分页面放

设置是弹窗，点一行进一个独立页面：

- **空间**：新建 / 编辑空间。新建时：选笑脸头像（或导入自己的照片）、
  改名字、选 AI（Muse / ChatGPT / Claude / Grok / 自定义网址，
  默认 Muse，收起显示）、选地区、点“随机生成指纹”（只生成一次，
  创建后不能改）、从订阅里挑一个代理（订阅默认收起，点开才看节点，
  节点也能长按测速），点“创建并进入”。
  创建前先校验三步——指纹一致性、节点连通、AI 首页可达，
  全通过才弹出登录浏览器；登了账号、点右上角“保存”，空间才正式建好，
  没保存之前在空间列表里一直是“未完成设置”。
  编辑时只能改头像、名字、AI、代理，指纹不能改。
  换 AI 要先问一句：换了就清空这个空间的登录（旧 AI 的账号就退出了）。
- **代理订阅**：订阅链接只在这里导入（HTTPS），新建空间时直接
  从里面挑节点，不用每个空间自己再导一次。导入失败不清空旧节点。
- **安全**：面容 ID 锁定、无代理时断网。
- **关于**：致谢蜂窝。

## 一个空间一个 AI（死规矩）

- 一个空间只能登录一个账号、一个 AI。新建时选 AI，首页就是它的官网；
  用户自己能换网址，不用我们内置一堆 AI。
- 导航守卫（`WKNavigationDelegate`）：主框架导航到别的 AI 的登录页
  （比如 Muse 空间里点开 chatgpt.com），直接拦下并提示
  “这个空间是 Muse 的，要用它请新建一个空间”。
  子资源、登录跳转不动，别把正常登录拦了。
- 打开链接前先去掉追踪参数（Brave 的做法）：utm_*、fbclid、gclid。
- 隐私脚本（`WebViewFactory` 里注入）：GPC
  （`navigator.globalPrivacyControl = true`）；删 dns-prefetch
  （`<link rel="dns-prefetch">` 会绕过代理直接解析域名，加载前就删掉，
  动态加的也盯着删）。
- 内核里追踪 / 广告域名直接拒掉（路由层，EasyList / AdGuard / hagezi
  的清单），请求不出手机。见 `docs/CORE.md`。

## 指纹：随机一次，之后定死

- 新建空间时按地区点“随机生成指纹”：先选一个真实机型原型，
  再从这个原型里取出一整套互相吻合的参数——9 个真实 iPhone 机型
  （15 / 15 Pro / 15 Pro Max / 16 / 16 Pro / 16 Pro Max / 16e / 17 / 17 Pro Max），
  每个原型自带真实屏幕点数、核心数、内存；iOS 版本、Safari 版本、
  触控点（5）、色深（24）、WebGL（Apple GPU）一起取，不混搭。
  时区按代理国家来，浏览器语言固定 en-US。
  绝不逐项随机拼，拼出来的指纹各部分对不上，比真机型更可疑。
  完整说明见 `docs/FINGERPRINT.md`。
- 指纹只生成一次，创建后不能修改。改指纹等于换了一个人，会被关联。
- 注入（`WKUserScript`，document start，全帧）：对照表是
  puppeteer-extra 的 stealth 插件 + Kuri + Spider。
  WebRTC / WebTransport / WebAuthn 默认堵死。

## 代理：订阅在 App 这一层，节点按空间分

- 订阅链接是一份秘密，只存在 App 这一层（`subscriptions.json`），
  每个空间只记自己挑的节点名字和订阅 ID。
- 解析支持 Clash YAML、sing-box JSON、base64 节点列表
  （vmess / vless / trojan / ss / socks5 链接）。
- HTTP / SOCKS5 节点直接指过去，不需要内核；
  VMess / VLESS / Trojan / SS / AnyTLS 节点指到这个空间的本地监听
  （127.0.0.1:18001），由进程内内核（sing-box libbox）提供，
  绝不悄悄直连。`docs/PROXY.md` 有完整设计，`docs/CORE.md` 是内核的说明。
- 代理默认是关的：没选节点就是关的，关了这个空间就离线。
- 测速：长按订阅测全部节点，长按节点只测它；显示 TCP 直连延迟，
  绿 <300ms、黄 <800ms、红是慢或超时；失败写原因，不只写“超时”。

## 结构

```
ContentView（主界面：浏览器 + 可拖动玻璃胶囊 + 菜单）
  ├─ BrowserView（一次只开一个 WKWebView）
  │    └─ WebViewFactory: WKWebsiteDataStore(forIdentifier: space.dataStoreID)
  ├─ OnboardingLoginView（新建空间的登录浏览器：登录 → 保存才建好）
  └─ SettingsView（弹窗：空间 / 代理订阅 / 安全 / 关于）
       ├─ CreateSpaceView（新建 / 编辑空间）
       ├─ SubscriptionsView（订阅与节点）
       ├─ SecurityCheckView（安全检测：leaks.psylo.app）
       └─ CreditsView（手表式蜂窝头像）
SpaceStore（spaces.json，activeSpaceID；首次启动自动建一个默认空间）
  ├─ FingerprintProfile（创建时随机一次，之后定死）
  ├─ ProxyConfig（安全模式：没代理 = 离线）
  └─ lastUsedAt（退出重进回到上次用的空间）
SubscriptionStore（subscriptions.json，App 级订阅）
ProxyManager.apply(space:to:) — 给空间自己的数据仓库配代理
（proxyConfigurations，iOS 17+），测通了才建 WebView。
任何一步失败 = 离线，绝不直连。
CoreManager — 进程内 libbox 内核：空间服务 18001，测速服务 18100
SingBoxConfig — 按订阅节点现场生成内核配置
SpaceValidator — 新建空间三步校验（指纹 / 节点 / AI 首页）
FingerprintScript — 指纹注入；FingerprintAudit — 指纹能力自检
ContentBlocker — 可选拦截器；SpaceBackupService — 配置备份
SwitchDiagnostics — 脱敏切换诊断（不记正文与凭证）
```

## iOS 26 / 液态玻璃

液态玻璃不是半透明图片，是一层实时材质：系统对玻璃后面的内容
采样、折射（边缘透镜）、高光、动态着色。所以玻璃必须浮在内容之上
才看得见——盖在纯色背景上是什么都没有的。

做法（苹果官方文章《Applying Liquid Glass to custom views》和
WWDC25 Session 323）：

- 标准组件用 Xcode 26 SDK 编译就自动变成玻璃，不用手写。
- 自定义的悬浮条、胶囊、头像、菜单用 `glassEffect` +
  `GlassEffectContainer`，只有能点的东西才用 `.interactive()`。
- 一组挨着的玻璃用同一个 `GlassEffectContainer` 包起来，共享采样区；
  玻璃和玻璃不叠放。
- 最低版本是 iOS 26.0，只用系统原生 Liquid Glass API，
  不再提供仿玻璃降级。

## 致谢蜂窝：为什么不卡

纯 SwiftUI 的上一版卡，是因为拖动、缩放时每一帧都改 @State，
整棵视图树重新布局、重新画阴影。

这一版按 Hexacon 和 WatchSpringboard 原型的做法写（UIScrollView 包装）：

- 一个 UIScrollView + 一个 contentView，图标位置只算一次，
  写死成 view.center，滚动、缩放时再也不算位置；
- 滚动、缩放只改每个图标的 CGAffineTransform（缩放），
  transform 不触发布局，系统在渲染层直接做；
- 缩放用 UIScrollView 自带的双指缩放（硬件加速）；
  头像图片只下载一次，缓存在内存里；图标上没有任何阴影，只有描边。

布局还是六边形坐标系：axial 坐标（q, r），图标按环一圈圈往外排，
整个蜂窝可拖动、可双指缩放，离屏幕中心越近图标越大。
收录规则：只放真正用到的项目（63 个），只看过、只对比过的不进蜂窝。

## v0.7.0 / v0.7.1 架构要点

- 运行时仅存在单个 libbox 空间隧道（`127.0.0.1:18001`）
  与测速隧道（`127.0.0.1:18100`）；所有空间统一绑定 `18001`。
- `CoreManager` 显式状态机
  （`stopped/preparing/starting/running/reloading/stopping/failed`）
  与按 `ProxyNode.endpointSignature` 的热复用识别，
  同节点切换零冷启，订阅刷新后不重复冷启。
- `SpaceStore.applyProxy` 事务化提交，失败自动回滚；
  恢复失败强制离线，绝不直连。
- `BrowserView` 五阶段就绪状态机：
  `coreReady` / `localProxyReady` / `exitVerified` /
  `pageReady` / `chatTransportReady`，节点验证缓存 5 分钟 TTL，
  `NWPathMonitor` 网络变化自动失效。
- `SwitchDiagnostics` 脱敏诊断：分别记录请求开始、响应头、
  SSE 首块/流结束/异常、WebSocket 建立/关闭/异常与 XHR 阶段耗时，
  绝不读取正文与凭证。
- `FingerprintAudit` 能力边界矩阵、`ContentBlocker` 可选/白名单拦截器、
  `SpaceBackupService` 配置备份、`Tests/KairoTests.swift` 回归测试。

## 诚实边界

- `WKWebsiteDataStore` 隔离的是网站存储，不是独立操作系统进程，
  也不是独立硬件身份。一台 iPhone 的真实硬件、WebKit 构建、GPU、
  Canvas 和 TLS 特征仍可能跨空间相同。
- 不承诺“网站绝对无法察觉”或“完全独立指纹”。
- 不通过伪造 UA、屏幕、GPU 等互相矛盾的值制造虚假的独立性。
- 任何代理健康检查、数据仓库绑定检查失败，都必须阻止真实网页加载。
- 账号唯一性由独立网站存储和产品使用规则实现；
  不能仅凭 Cookie 存在就证明登录账号身份。
