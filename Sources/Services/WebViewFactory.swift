import WebKit

/// Builds one WKWebView per Space — and only one at a time.
/// iOS 17+: `WKWebsiteDataStore(forIdentifier:)` gives a persistent,
/// isolated store per Space. A page in Space A cannot read Space B's
/// cookies, localStorage or cache, because it never gets B's store.
@MainActor
enum WebViewFactory {
    @available(iOS 17.0, *)
    static func makeWebView(for space: Space) -> WKWebView {
        CrashTrace.log("WebViewFactory.makeWebView store")
        let dataStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        if space.proxyEnabled, let configs = try? ProxyManager.proxyConfigurations(for: space.proxy) {
            CrashTrace.log("WebViewFactory.makeWebView proxyAssign")
            dataStore.proxyConfigurations = configs
        } else {
            dataStore.proxyConfigurations = []
        }
        CrashTrace.log("WebViewFactory.makeWebView config")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        if space.lockdownMode {
            CrashTrace.log("WebViewFactory.makeWebView lockdown")
            config.defaultWebpagePreferences.isLockdownModeEnabled = true
        }
        // 注意：不要在这里给每个 WebView 一个新的 WKProcessPool
        // （v0.3.15 试过，翻车了）：新 processPool 会让 WebKit
        // 换一个数据仓库实例，apply() 配的 proxyConfigurations
        // 配不到这个 WebView 真正用的实例上，读回来是空的，
        // 浏览器直接显示“代理没有配上”（2026-12-03 真机）。
        // 所以用默认 processPool（和 v0.3.13 一样），
        // 代理配到 WebView 真正用的实例上这件事，
        // 由 MuseWebView.makeUIView 里直接对
        // webView.configuration.websiteDataStore 再配一次来保证
        // （见 BrowserView，v0.3.16）。
        // No shared process pool across Spaces: default pool is per-config
        // when the data store differs; do not set a shared pool here.
        CrashTrace.log("WebViewFactory.makeWebView scripts")
        addPrivacyScripts(to: config, fingerprint: space.fingerprint, seed: space.canvasFarbling ? space.identitySeed : 0)
        CrashTrace.log("WebViewFactory.makeWebView initWKWebView")
        let webView = WKWebView(frame: .zero, configuration: config)
        CrashTrace.log("WebViewFactory.makeWebView userAgent")
        webView.customUserAgent = space.fingerprint.userAgent
        webView.allowsBackForwardNavigationGestures = true
        CrashTrace.log("WebViewFactory.makeWebView done")
        return webView
    }

    /// 隐私脚本（DuckDuckGo / Brave / Firefox / Psylo 的做法，
    /// 都是公开的注入脚本，不用私有 API）：
    /// 1. GPC（Global Privacy Control）：告诉网站“不要卖我的数据”，
    ///    `navigator.globalPrivacyControl = true`。请求头 Sec-GPC
    ///    公开 API 加不上（WKWebView 改不了所有请求的头），
    ///    JS 信号是现在能做的部分。
    /// 2. 删 dns-prefetch：网页里的 `<link rel="dns-prefetch">`
    ///    会绕过代理直接解析域名（Mysk / Psylo 2026 年 8 月发现的
    ///    WebKit 代理绕过三件套之一），页面加载前就删掉，
    ///    后面动态加的也用 MutationObserver 盯着删。
    ///    注意：这只是尽力而为——WebKit 在解析 <head> 时可能
    ///    在脚本跑起来之前就已经触发了预取，公开 API 里没有
    ///    真正的开关。只有系统级隧道能彻底堵住它。
    /// 3. 指纹注入（FingerprintScript）：页面里读到的时区、语言、
    ///    屏幕、WebGL，全改成这个空间固定指纹里的值；WebRTC /
    ///    WebTransport / WebAuthn 三个泄漏口默认堵死。
    ///    注入时机都是 document start，全帧（含子帧）。
    private static func addPrivacyScripts(to config: WKWebViewConfiguration, fingerprint: FingerprintProfile, seed: UInt32) {
        let controller = config.userContentController
        if let ruleList = ContentBlocker.cachedRuleList {
            controller.add(ruleList)
        }
        controller.addUserScript(WKUserScript(
            source: "Object.defineProperty(navigator,'globalPrivacyControl',{get:function(){return true},configurable:true});",
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(WKUserScript(
            source: """
                (function(){
                  function strip(){
                    try{
                      document.querySelectorAll('link[rel="dns-prefetch"]').forEach(function(e){e.remove();});
                      document.querySelectorAll('a[ping]').forEach(function(e){e.removeAttribute('ping');});
                    }catch(_){}
                  }
                  function watch(){var r=document.documentElement;if(!r){return;}new MutationObserver(function(){strip();}).observe(r,{childList:true,subtree:true});}
                  strip();
                  if(document.readyState==='loading'){document.addEventListener('DOMContentLoaded',function(){strip();watch();});}else{watch();}
                })();
                """,
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        // 再加一道：<meta http-equiv="x-dns-prefetch-control" content="off">
        // 告诉浏览器根本不要预取 DNS（Chrome / Firefox 的标准开关，
        // WebKit 也认）。只删 link 标签不够——WebKit 在解析 <head>
        // 时可能在脚本跑起来之前就已经触发了预取（真机上
        // leaks.psylo.app 的 <link> dns-prefetch 一栏直接显示
        // 中国移动的解析器，2026-12-03）。这个 meta 标签插在
        // head 最前面，越早越好；子帧也要（forMainFrameOnly: false）。
        // 注意：公开 API 里没有真正的预取总开关，这是能做的上限，
        // 只有系统级隧道能彻底堵住它。配合 final=proxy-dns（v0.3.14），
        // 正常浏览的 DNS 不再走系统解析器。
        controller.addUserScript(WKUserScript(
            source: """
                (function(){
                  function addDnsOff(){
                    try {
                      if (!document.head || document.querySelector('meta[http-equiv="x-dns-prefetch-control"]')) { return; }
                      var m = document.createElement('meta');
                      m.setAttribute('http-equiv', 'x-dns-prefetch-control');
                      m.setAttribute('content', 'off');
                      document.head.appendChild(m);
                    } catch (_) {}
                  }
                  if (document.head) { addDnsOff(); }
                  else if (document.readyState === 'loading') { document.addEventListener('DOMContentLoaded', addDnsOff, { once: true }); }
                })();
                """,
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.addUserScript(FingerprintScript.userScript(for: fingerprint, seed: seed))
        let httpsOnly = UserDefaults.standard.object(forKey: "httpsOnly") as? Bool ?? true
        if httpsOnly {
            controller.addUserScript(WKUserScript(
                source: httpsUpgradeScriptSource(),
                injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        controller.addUserScript(WKUserScript(
            source: SwitchDiagnostics.metadataObserverScriptSource(),
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// 强化 HTTPS 防护脚本（v0.7.4）：
    /// 1. 注入 CSP `upgrade-insecure-requests`，提示 WebKit 自动升级页面内图片、样式、脚本等明文子资源；
    /// 2. 拦截 `fetch`、`XMLHttpRequest`、`WebSocket` 与 `navigator.sendBeacon` 的明文 `http://` / `ws://`（排除 `localhost` / `127.0.0.1` / `[::1]`），升级为 `https://` / `wss://`；
    /// 3. 对动态插入或修改的 `img` / `script` / `link` / `iframe` / `video` / `audio` / `source` / `form` 升级 `src` / `href` / `action`。
    /// 边界说明：WebKit 公开 API 无法在 `atDocumentStart` 脚本运行前拦截 HTML 预解析器发起的极早期标签请求，亦无法改写未受 CSP 覆盖的第三方样式内联 `url(http://...)`；完整系统级兜底仍需系统网络扩展。
    nonisolated static func httpsUpgradeScriptSource() -> String {
        """
        (function(){
          "use strict";
          if (window.__kairoHTTPSUpgradeInstalled) { return; }
          window.__kairoHTTPSUpgradeInstalled = true;
          function injectCSP() {
            try {
              if (!document.head || document.querySelector('meta[http-equiv="Content-Security-Policy"][content*="upgrade-insecure-requests"]')) { return; }
              var m = document.createElement("meta");
              m.setAttribute("http-equiv", "Content-Security-Policy");
              m.setAttribute("content", "upgrade-insecure-requests");
              document.head.insertBefore(m, document.head.firstChild);
            } catch (_) {}
          }
          if (document.head) { injectCSP(); }
          else if (document.readyState === "loading") { document.addEventListener("DOMContentLoaded", injectCSP, { once: true }); }
          function isLoopbackHost(host) {
            var h = String(host || "").toLowerCase();
            return h === "localhost" || h === "127.0.0.1" || h === "[::1]" || h === "::1";
          }
          function upgradeURL(raw, allowWS) {
            try {
              var u = new URL(String(raw || ""), window.location.href);
              if (isLoopbackHost(u.hostname)) { return String(raw); }
              if (u.protocol === "http:") {
                u.protocol = "https:";
                if (u.port === "80") { u.port = ""; }
                return u.toString();
              }
              if (allowWS && u.protocol === "ws:") {
                u.protocol = "wss:";
                if (u.port === "80") { u.port = ""; }
                return u.toString();
              }
              return String(raw);
            } catch (_) { return raw; }
          }
          if (typeof window.fetch === "function") {
            var origFetch = window.fetch;
            window.fetch = new Proxy(origFetch, {
              apply: function(target, thisArg, args) {
                if (args && args.length > 0) {
                  if (typeof args[0] === "string") {
                    args[0] = upgradeURL(args[0], false);
                  } else if (args[0] && typeof args[0].url === "string" && typeof Request === "function") {
                    var up = upgradeURL(args[0].url, false);
                    if (up !== args[0].url) { args[0] = new Request(up, args[0]); }
                  }
                }
                return Reflect.apply(target, thisArg, args);
              }
            });
          }
          if (typeof window.XMLHttpRequest === "function") {
            var origOpen = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = new Proxy(origOpen, {
              apply: function(target, thisArg, args) {
                if (args && args.length >= 2 && typeof args[1] === "string") {
                  args[1] = upgradeURL(args[1], false);
                }
                return Reflect.apply(target, thisArg, args);
              }
            });
          }
          if (typeof window.WebSocket === "function") {
            var OrigWS = window.WebSocket;
            window.WebSocket = new Proxy(OrigWS, {
              construct: function(target, args, newTarget) {
                if (args && args.length > 0 && typeof args[0] === "string") {
                  args[0] = upgradeURL(args[0], true);
                }
                return Reflect.construct(target, args, newTarget);
              }
            });
          }
          if (typeof navigator !== "undefined" && typeof navigator.sendBeacon === "function") {
            var origBeacon = navigator.sendBeacon.bind(navigator);
            navigator.sendBeacon = function(url, data) {
              return origBeacon(typeof url === "string" ? upgradeURL(url, false) : url, data);
            };
          }
          var subresourceAttrs = ["src", "href", "action"];
          function upgradeElement(el) {
            if (!el || typeof el.getAttribute !== "function") { return; }
            for (var i = 0; i < subresourceAttrs.length; i++) {
              var attr = subresourceAttrs[i];
              var val = el.getAttribute(attr);
              if (val && /^http:\\/\\//i.test(val)) {
                var up = upgradeURL(val, false);
                if (up !== val) { el.setAttribute(attr, up); }
              }
            }
          }
          if (typeof Element !== "undefined" && Element.prototype && typeof Element.prototype.setAttribute === "function") {
            var origSetAttr = Element.prototype.setAttribute;
            Element.prototype.setAttribute = function(name, value) {
              var lower = String(name || "").toLowerCase();
              if ((lower === "src" || lower === "href" || lower === "action") && typeof value === "string" && /^http:\\/\\//i.test(value)) {
                value = upgradeURL(value, false);
              }
              return origSetAttr.call(this, name, value);
            };
          }
          function scanSubresources(root) {
            try {
              if (!root || typeof root.querySelectorAll !== "function") { return; }
              root.querySelectorAll("img[src^='http://'],script[src^='http://'],link[href^='http://'],iframe[src^='http://'],video[src^='http://'],audio[src^='http://'],source[src^='http://'],form[action^='http://']").forEach(upgradeElement);
            } catch (_) {}
          }
          function observeSubresources() {
            var root = document.documentElement;
            if (!root || typeof MutationObserver !== "function") { return; }
            scanSubresources(document);
            new MutationObserver(function(mutations) {
              for (var i = 0; i < mutations.length; i++) {
                var added = mutations[i].addedNodes || [];
                for (var j = 0; j < added.length; j++) {
                  upgradeElement(added[j]);
                  scanSubresources(added[j]);
                }
              }
            }).observe(root, { childList: true, subtree: true });
          }
          if (document.readyState === "loading") { document.addEventListener("DOMContentLoaded", observeSubresources, { once: true }); }
          else { observeSubresources(); }
        })();
        """
    }

    @available(iOS 17.0, *)
    static func verifyBinding(_ webView: WKWebView, expected: UUID) -> Bool {
        // Same check as ldjx7's verify_desktop_profile_binding, iOS side:
        // the live store's identifier must equal the Space's UUID.
        guard let actual = webView.configuration.websiteDataStore.identifier else { return false }
        return actual.uuidString.lowercased() == expected.uuidString.lowercased()
    }
}
