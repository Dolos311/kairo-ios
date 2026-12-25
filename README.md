# Kairo

[简体中文](README.md) | [English](README.en.md)

> iOS 多账号 AI 浏览器：一个空间，一个账号，一个 AI。原生登录、独立隔离、失败即离线。

Kairo 是一款原生 iOS 26+ 浏览器（SwiftUI + 系统 WebKit），专为多账号
使用 AI 网站而做。每个账号住在自己的「空间」里：登录状态、Cookie、
缓存、指纹、代理全部按空间隔离，账号之间互不串扰。当前版本：v0.8.2。

不是群聊，也不是协议逆向：所有 AI 都在官方网站里原生登录、原生使用，
自动跟随官方页面迭代。

## 核心特性

### 多账号隔离

- **一个空间 = 一个账号 = 一个 AI**：每个空间只能登录一个账号、一个 AI
  （Muse、ChatGPT、Claude、Grok，或自己填的网址）。在 Muse 空间里
  打开 ChatGPT 的登录页会被拦下，杜绝跨 AI 串号。
- **独立数据仓库**：每个空间有自己的 `WKWebsiteDataStore`，Cookie、
  登录态、缓存、网站存储全部物理隔离。
- **一次只开一个空间**：切换时销毁旧 WebView，用新空间自己的数据仓库
  重建；退出重进回到上次用的空间。
- **指纹一次定死**：创建空间时随机生成浏览器指纹，之后不能改，
  每个空间的指纹彼此独立、长期稳定。
- **Cookie 导入**：可把匹配当前 AI 域名的 Cookie（Netscape cookies.txt
  或 JSON）导入某个空间，免去重复登录。

### 原生登录

- 在官方网站里完成全部登录流程，不拦截、不篡改私有接口协议。
- 界面是中文，浏览器保持英文（指纹一致性需要）。
- 第一次打开自动建一个默认空间，直接进入 muse.ai。
- 主界面就是全屏浏览器，没有地址栏、没有底部栏；右上角一个可拖动的
  玻璃胶囊（当前空间头像 + 名字），点开是状态与安全检测、网页导航、
  切换空间、新建空间、设置。

### 每空间独立代理，失败即离线

- 代理按空间配置，用 iOS 17+ 公开 API
  `WKWebsiteDataStore.proxyConfigurations`，是浏览器级代理，
  不走系统 VPN / TUN，不影响其他 App。
- HTTP / SOCKS5 节点直连；VMess / VLESS / Trojan / SS / AnyTLS 节点走
  进程内内核 sing-box libbox（v1.14.7），只跑在 App 进程里。
- **Fail-Closed**：代理默认关闭，关了这个空间就离线；代理没配好、
  内核没起来、节点不通，全部离线，绝不悄悄回退直连、暴露真实 IP。
- 订阅导入只接受 HTTPS 链接，支持 Clash YAML、sing-box JSON、
  base64 节点列表；超过 12 小时未更新时打开 App 自动刷新。
- 长按订阅或单个节点测速：绿 <300ms、黄 <800ms、红是慢或超时。

## 安全原则

- **隔离**：数据仓库、指纹、代理、内核全部按空间分，账号边界清晰。
- **安全**：失败即离线、绝不直连；本地配置 AES-GCM 加密，
  面容 ID 锁定；订阅链接只存在 App 里，不记日志、不上传。
- **最轻**：原生 SwiftUI + 系统 WebKit，没有 Electron、Chromium、Tauri。
- 内置安全检测：菜单 → 安全检测，在当前空间自己的浏览器里打开
  leaks.psylo.app 自查出口 IP 与 DNS。

## 快速开始

1. **新建空间**：设置 → 空间 → 新建。选头像、改名字、选 AI
   （默认 Muse）、随机生成指纹（只生成一次）、从订阅里挑一个代理
   节点，点「创建并进入」。先校验三步（指纹一致性、节点连通、
   AI 首页可达），全通过才弹出登录浏览器；登录后点右上角「保存」，
   空间才正式建好。
2. **导入订阅**：设置 → 代理订阅，粘贴 HTTPS 订阅链接。导入时写清
   「导入 N 个节点，跳过 M 个」，跳过的列出名字和原因。
3. **切换空间**：点右上角头像，选一个空间即可。

## 构建

GitHub Actions（`.github/workflows/ios.yml`）：macOS（macos-26-intel）、
Xcode 26、iOS 26 SDK，产出未签名 `build/Kairo-unsigned.ipa`。
未签名 IPA 就是最终交付物：不上架 App Store，CI 里不签名，
用自己的工具签名安装。本地构建需要 macOS + Xcode 26：

```bash
bash scripts/build-ios-ipa.sh
```

## 文档

- `docs/ARCHITECTURE.md` —— 整体架构
- `docs/PROXY.md` —— 每空间代理
- `docs/CORE.md` —— 进程内内核 libbox
- `docs/FINGERPRINT.md` —— 指纹
- `docs/ANTIDETECT.md` —— 防检测：做到哪、做不到哪
- `docs/PRODUCT_PRINCIPLES.md` —— 产品原则
- `docs/FUTURE.md` —— 后续方向
- `CHANGELOG.md` —— 版本历史

## 致谢

所有真正用到的开源项目都在 App 里：设置 → 关于 → 致谢与参考项目
（Apple Watch 式蜂窝，点头像放大），一共 63 个，只收录真正用到的。
完整清单见 `docs/CREDITS.md`。

## 说明

Kairo 是独立的浏览器工具，与 Meta、OpenAI、Anthropic、xAI 等
AI 服务提供方无任何隶属或背书关系。使用时请遵守各平台的服务条款
及所在地区法律法规；隔离与防关联机制旨在保护账号边界与隐私，
不构成对平台风控策略的绝对免疫保证。

## 贡献者

- Dolos311
- Gemini

完整名单见 `CONTRIBUTORS.md`。

## 协议

本项目采用 [GNU General Public License v3.0](LICENSE)（GPL-3.0）开源。
GPL-3.0 允许商业使用；使用、修改与分发时须遵守 GPL-3.0 的条款，
包括保留版权与许可声明，并在分发时提供对应源码。
项目内嵌的 sing-box libbox 同样采用 GPL-3.0。
