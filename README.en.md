# Kairo

[简体中文](README.md) | [English](README.en.md)

> An iOS multi-account AI browser: one Space, one account, one AI.
> Native sign-in, independent isolation, fail-closed offline.

Kairo is a native iOS 26+ browser (SwiftUI + system WebKit) built for
using AI websites with multiple accounts. Each account lives in its own
"Space": sign-in state, cookies, cache, fingerprint, and proxy are all
isolated per Space, so accounts never bleed into each other.
Current version: v0.8.2.

It is not a group chat, and it does not reverse-engineer any protocol:
every AI is used natively on its official website, signing in natively
and following the official pages as they evolve.

## Core features

### Multi-account isolation

- **One Space = one account = one AI**: each Space can sign in to only
  one account and one AI (Muse, ChatGPT, Claude, Grok, or a URL you
  enter yourself). Opening a ChatGPT sign-in page inside a Muse Space
  is blocked, preventing cross-AI account mix-ups.
- **Independent data store**: each Space has its own
  `WKWebsiteDataStore`; cookies, sign-in state, cache, and website
  storage are all physically isolated.
- **One Space open at a time**: switching destroys the old WebView and
  rebuilds it with the new Space's own data store; relaunching returns
  to the Space you used last.
- **Fingerprint fixed once**: a browser fingerprint is randomly
  generated when a Space is created and cannot be changed afterwards;
  each Space's fingerprint is independent and stable over time.
- **Cookie import**: cookies matching the current AI's domain
  (Netscape cookies.txt or JSON) can be imported into a Space to avoid
  signing in again.

### Native sign-in

- The entire sign-in flow happens on the official website; no private
  API protocols are intercepted or tampered with.
- The app UI is in Chinese, while the browser stays in English
  (for fingerprint consistency).
- On first launch a default Space is created automatically and opens
  muse.ai directly.
- The main screen is a full-screen browser with no address bar and no
  bottom bar; a draggable glass capsule in the top-right corner
  (current Space avatar + name) opens status and security checks,
  web navigation, Space switching, new Space creation, and settings.

### Per-Space proxy, fail-closed offline

- The proxy is configured per Space using the iOS 17+ public API
  `WKWebsiteDataStore.proxyConfigurations`. It is a browser-level
  proxy, not a system VPN / TUN, and does not affect other apps.
- HTTP / SOCKS5 nodes connect directly; VMess / VLESS / Trojan / SS /
  AnyTLS nodes go through the in-process sing-box libbox core
  (v1.14.7), which runs only inside the app process.
- **Fail-closed**: the proxy is off by default, and off means the
  Space is offline. If the proxy is not configured, the core fails to
  start, or the node is unreachable, the Space stays offline — it
  never silently falls back to a direct connection and exposes the
  real IP.
- Subscription import accepts HTTPS links only, supporting Clash YAML,
  sing-box JSON, and base64 node lists; subscriptions not updated for
  over 12 hours refresh automatically when the app opens.
- Long-press a subscription or a single node to test speed:
  green <300ms, yellow <800ms, red means slow or timed out.

## Security principles

- **Isolation**: data store, fingerprint, proxy, and core are all
  separated per Space, with clear account boundaries.
- **Safety**: fail-closed offline, never direct; local configuration
  is encrypted with AES-GCM and locked with Face ID; subscription
  links stay inside the app only — never logged, never uploaded.
- **Lightest**: native SwiftUI + system WebKit, no Electron,
  Chromium, or Tauri.
- Built-in security check: menu → Security Check opens
  leaks.psylo.app inside the current Space's own browser to verify
  the exit IP and DNS.

## Quick start

1. **Create a Space**: Settings → Spaces → New. Pick an avatar, set a
   name, choose an AI (Muse by default), randomly generate a
   fingerprint (generated only once), pick a proxy node from a
   subscription, and tap "Create and Enter". Three checks run first
   (fingerprint consistency, node connectivity, AI homepage
   reachability); only when all pass does the sign-in browser appear.
   After signing in, tap "Save" in the top-right corner to finish
   creating the Space.
2. **Import a subscription**: Settings → Proxy Subscriptions, paste an
   HTTPS subscription link. The import clearly reports "Imported N
   nodes, skipped M", listing the names and reasons for skipped ones.
3. **Switch Spaces**: tap the avatar in the top-right corner and pick
   a Space.

## Build

GitHub Actions (`.github/workflows/ios.yml`): macOS (macos-26-intel),
Xcode 26, iOS 26 SDK, producing the unsigned
`build/Kairo-unsigned.ipa`. The unsigned IPA is the final deliverable:
it is not submitted to the App Store and is not signed in CI; sign and
install it with your own tools. Local builds require macOS + Xcode 26:

```bash
bash scripts/build-ios-ipa.sh
```

## Documentation

- `docs/ARCHITECTURE.md` — overall architecture
- `docs/PROXY.md` — per-Space proxy
- `docs/CORE.md` — in-process libbox core
- `docs/FINGERPRINT.md` — fingerprinting
- `docs/ANTIDETECT.md` — anti-detection: what is and isn't covered
- `docs/PRODUCT_PRINCIPLES.md` — product principles
- `docs/FUTURE.md` — future directions
- `CHANGELOG.md` — version history

## Credits

Every open-source project actually used is credited in the app:
Settings → About → Credits & References (Apple Watch-style honeycomb,
tap an avatar to enlarge) — 63 projects in total, only ones actually
used. The full list is in `docs/CREDITS.md`.

## Disclaimer

Kairo is an independent browser tool and is not affiliated with or
endorsed by Meta, OpenAI, Anthropic, xAI, or any other AI service
provider. Please comply with each platform's terms of service and the
laws and regulations of your region when using it. The isolation and
anti-association mechanisms are intended to protect account boundaries
and privacy, and do not constitute an absolute guarantee of immunity
from platform risk-control policies.

## Contributors

- Dolos311
- Gemini

See `CONTRIBUTORS.md` for the full list.

## License

This project is licensed under the
[GNU General Public License v3.0](LICENSE) (GPL-3.0).
GPL-3.0 permits commercial use; use, modification, and distribution
must comply with the GPL-3.0 terms, including preserving copyright
and license notices and providing the corresponding source code when
distributing. The bundled sing-box libbox is also licensed under
GPL-3.0.
