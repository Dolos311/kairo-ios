# Kairo

Kairo 是一款原生 iOS 26+ 浏览器（SwiftUI + 系统 WebKit），不是群聊。

它是给 Ling 的家人做的：家里每个人都用 Muse AI，Kairo 让每个人拥有
一个独立、隔离的 AI 浏览器空间。Ling 给每个人分配任务，大家各自在
自己的空间里看、各自登录，浏览器和账号互不串。当前版本：v0.8.0 beta。

## 一个空间 = 一个人 = 一个 AI

- 一个空间只能登录一个账号、一个 AI：Muse、ChatGPT、Claude、Grok，
  或自己填的网址。在 Muse 空间里打开 ChatGPT 的登录页会被拦下。
- 每个空间有自己独立的 `WKWebsiteDataStore`：Cookie、登录、缓存、
  网站存储全部按空间分，空间之间不串。
- 一次只开一个空间。退出重进，会回到上次用的空间。

## 三个原则

- **隔离**：数据仓库、指纹、代理、内核全部按空间分。
- **安全**：代理没配好、内核没起来、节点不通，都是离线，绝不悄悄直连。
  指纹随机一次、创建后定死；本地配置 AES-GCM 加密，面容 ID 锁定。
- **最轻**：原生 SwiftUI + 系统 WebKit，没有 Electron、Chromium、Tauri。

界面是中文，浏览器是英文（指纹需要）。第一次打开自动建一个默认空间，直接进 muse.ai。

## 主界面

主界面就是浏览器全屏，没有地址栏、没有底部栏。右上角一个可拖动的玻璃胶囊
（当前空间头像 + 名字），点开菜单：状态与安全检测、网页导航、切换空间、
新建空间、设置。代理和高级配置都在设置里。

## 怎么用

1. **新建空间**：设置 → 空间 → 新建。选头像、改名字、选 AI（默认 Muse）、
   点“随机生成指纹”（只生成一次，之后不能改）、从订阅里挑一个代理节点，
   点“创建并进入”。先校验三步（指纹一致性、节点连通、AI 首页可达），
   全通过才弹出登录浏览器；登了账号、点右上角“保存”，空间才正式建好。
2. **导入订阅**：设置 → 代理订阅，只导入 HTTPS 链接。支持 Clash YAML、
   sing-box JSON、base64 节点列表。订阅超过 12 小时没更新，打开 App 自动拉一次；
   也可以点“全部刷新”。导入时写清“导入 N 个节点，跳过 M 个”，跳过的列出名字和原因。
3. **测速**：长按一个订阅测它下面所有节点，长按单个节点只测它。
   显示的数字是 TCP 直连延迟（和 Shadowrocket 同一个口径），绿 <300ms、黄 <800ms、红是慢或超时。
4. **切换空间**：点右上角头像，选一个空间。切换时旧 WebView 销毁，
   新空间从自己的数据仓库建一个新 WebView。
5. **安全检测**：菜单 → 安全检测，在这个空间自己的浏览器里打开 leaks.psylo.app 自查。

## 代理是怎么做的（简述）

- 每个空间的代理是浏览器级的，不走系统 VPN / TUN：用 iOS 17+ 的公开 API
  `WKWebsiteDataStore.proxyConfigurations`，每个空间配自己的代理。
- HTTP / SOCKS5 节点直接指过去；VMess / VLESS / Trojan / SS / AnyTLS 节点
  走进程内内核 sing-box libbox（v1.14.7），监听本地 127.0.0.1:18001。
  内核只跑在 App 进程里，不碰别的 App。
- 代理默认是关的：关了这个空间就离线。失败就离线，绝不直连。
- 浏览域名走代理里的 DoH（1.1.1.1）；AI 首页和 Meta 登录/聊天域名强制走代理 DoH；
  测速只用本地 DNS。订阅链接是秘密，只存在 App 里，不记日志、不上传。
- 完整设计见 `docs/PROXY.md`，内核见 `docs/CORE.md`，指纹见 `docs/FINGERPRINT.md`。

## 构建（GitHub Actions，未签名 IPA）

CI：`.github/workflows/ios.yml` —— macOS（macos-26-intel）、Xcode 26、iOS 26 SDK，
产出 `build/Kairo-unsigned.ipa`。未签名 IPA 就是最终交付物：不上架，CI 里不签名，
用户用自己的工具签。本地构建需要 macOS + Xcode 26（`bash scripts/build-ios-ipa.sh`）。

## 致谢

所有真正用到的项目都在 App 里：设置 → 关于 → 致谢与参考项目（Apple Watch 式蜂窝，
点头像放大）。一共 63 个，只收录真正用到的；只看过、只对比过的不进蜂窝。
完整清单见 `docs/CREDITS.md`；Presidio、Guardrails 标着“以后”，见 `docs/FUTURE.md`。

## 文档

- `docs/ARCHITECTURE.md` —— 整体架构
- `docs/PROXY.md` —— 每空间代理
- `docs/CORE.md` —— 进程内内核 libbox
- `docs/FINGERPRINT.md` —— 指纹
- `docs/ANTIDETECT.md` —— 防检测：做到哪、做不到哪
- `docs/PRODUCT_PRINCIPLES.md` —— 产品原则
- `docs/FUTURE.md` —— 以后：不只 Muse，AI 安全为主
- `CHANGELOG.md` —— 版本历史
