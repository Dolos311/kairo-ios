import Foundation
import WebKit

/// 隐私安全的空间切换与网络请求生命周期诊断系统（v0.7.4）。
///
/// 严格脱敏边界：
/// - 绝不读取或记录请求体、响应体、Cookie、Authorization、API Key、Token、用户输入聊天内容、登录表单、完整请求头或 URL Query/Fragment 参数；
/// - 日志与导出报告均执行深度脱敏：剥离嵌入文本中的 URL Query/Fragment 与 user:pass@、脱敏 Bearer / sk- / AIza / ghp_ / xox* / token= / password= / cookie= / auth=；
/// - 严格分离 Fetch / SSE / XHR / WebSocket 四类通道指标，准确区分 WS 握手耗时与建连后生命周期持续时间。
@MainActor
final class SwitchDiagnostics: ObservableObject {
    static let shared = SwitchDiagnostics()

    struct FetchMetrics: Codable, Equatable {
        var headersDurationMs: Int?
        var totalDurationMs: Int?
        var statusCode: Int?
        var lastPhase: String?
    }

    struct SSEMetrics: Codable, Equatable {
        var headersDurationMs: Int?
        var firstChunkMs: Int?
        var totalDurationMs: Int?
        var statusCode: Int?
        var lastPhase: String?
    }

    struct XHRMetrics: Codable, Equatable {
        var headersDurationMs: Int?
        var totalDurationMs: Int?
        var statusCode: Int?
        var lastPhase: String?
    }

    struct WebSocketMetrics: Codable, Equatable {
        /// WebSocket 建连握手耗时（tOpen - t0，或未建连即失败时的握手失败耗时）。
        var connectDurationMs: Int?
        /// WebSocket 建连成功后的活跃连接持续时间（Date.now() - tOpen；未建连成功则为 0）。
        var connectionDurationMs: Int?
        /// WebSocket close frame 状态码（如 1000 / 1006），非 HTTP 状态码。
        var closeCode: Int?
        var wasClean: Bool?
        var lastPhase: String?
    }

    struct SwitchRecord: Identifiable, Codable {
        let id: UUID
        var switchStartedAt: Date
        var fromSpaceID: UUID?
        var fromSpaceName: String?
        var toSpaceID: UUID
        var toSpaceName: String
        var oldWebViewStoppedAt: Date?
        var oldWebViewDismantledAt: Date?
        var newWebViewCreatedAt: Date?
        var dataStoreID: UUID?
        var proxyAppliedAt: Date?
        var coreReused: Bool = false
        var coreStateAtSwitch: String?
        var coreListeningPort: Int?
        var coreOwnerSpaceID: UUID?
        var localPortReachable: Bool?
        var healthCheckPassed: Bool?
        var healthCheckSummary: String?
        var firstRequestAt: Date?
        var pageLoadFinishedAt: Date?

        // P1: Fetch / SSE / XHR / WebSocket 四通道完全独立指标
        var firstChatRequestAt: Date?
        var firstChatTransport: String?
        var fetchMetrics: FetchMetrics?
        var sseMetrics: SSEMetrics?
        var xhrMetrics: XHRMetrics?
        var webSocketMetrics: WebSocketMetrics?
        var lastChatPhase: String?

        var errorCategory: String?
        var errorCode: Int?
        var errorSummary: String?
    }

    struct LifecycleEvent: Identifiable, Codable {
        let id: UUID
        let timestamp: Date
        let spaceID: UUID?
        let stage: String
        let detail: String
    }

    @Published private(set) var switches: [SwitchRecord] = []
    @Published private(set) var events: [LifecycleEvent] = []
    @Published private(set) var activeSwitchID: UUID?

    private let maxSwitches = 40
    private let maxEvents = 160

    private init() {}

    func beginSwitch(from fromSpace: Space?, to toSpace: Space) -> UUID {
        let record = SwitchRecord(
            id: UUID(),
            switchStartedAt: Date(),
            fromSpaceID: fromSpace?.id,
            fromSpaceName: fromSpace?.name,
            toSpaceID: toSpace.id,
            toSpaceName: toSpace.name,
            dataStoreID: toSpace.dataStoreID
        )
        switches.append(record)
        if switches.count > maxSwitches {
            switches.removeFirst(switches.count - maxSwitches)
        }
        activeSwitchID = record.id
        logEvent(spaceID: toSpace.id, stage: "switch_begin",
                 detail: "from=\(fromSpace?.id.uuidString.prefix(8) ?? "none") to=\(toSpace.id.uuidString.prefix(8))")
        return record.id
    }

    func markOldWebViewStopped(spaceID: UUID) {
        updateLatest(forFromOrTo: spaceID) { rec in
            if rec.oldWebViewStoppedAt == nil { rec.oldWebViewStoppedAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "webview_stop", detail: "stopLoading issued")
    }

    func markOldWebViewDismantled(spaceID: UUID) {
        updateLatest(forFromOrTo: spaceID) { rec in
            if rec.oldWebViewDismantledAt == nil { rec.oldWebViewDismantledAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "webview_dismantle", detail: "dismantleUIView completed")
    }

    func markCoreTransition(
        spaceID: UUID,
        reused: Bool,
        state: String,
        port: Int?,
        ownerID: UUID?,
        portReachable: Bool?
    ) {
        updateActive(for: spaceID) { rec in
            rec.coreReused = reused
            rec.coreStateAtSwitch = state
            rec.coreListeningPort = port
            rec.coreOwnerSpaceID = ownerID
            rec.localPortReachable = portReachable
        }
        logEvent(
            spaceID: spaceID,
            stage: reused ? "core_reused" : "core_started",
            detail: "state=\(state) port=\(port.map(String.init) ?? "none") reachable=\(portReachable.map(String.init) ?? "n/a")"
        )
    }

    func markProxyApplied(spaceID: UUID, dataStoreID: UUID, healthPassed: Bool, summary: String) {
        updateActive(for: spaceID) { rec in
            rec.proxyAppliedAt = Date()
            rec.dataStoreID = dataStoreID
            rec.healthCheckPassed = healthPassed
            rec.healthCheckSummary = Self.sanitize(summary)
        }
        logEvent(spaceID: spaceID, stage: "proxy_applied",
                 detail: "ds=\(dataStoreID.uuidString.prefix(8)) health=\(healthPassed)")
    }

    func markWebViewCreated(spaceID: UUID, dataStoreID: UUID) {
        updateActive(for: spaceID) { rec in
            rec.newWebViewCreatedAt = Date()
            rec.dataStoreID = dataStoreID
        }
        logEvent(spaceID: spaceID, stage: "webview_created", detail: "ds=\(dataStoreID.uuidString.prefix(8))")
    }

    func markFirstRequest(spaceID: UUID, sanitizedURL: String) {
        let clean = Self.sanitizeURL(sanitizedURL)
        updateActive(for: spaceID) { rec in
            if rec.firstRequestAt == nil { rec.firstRequestAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "first_request", detail: clean)
    }

    func markPageLoadFinished(spaceID: UUID, sanitizedURL: String) {
        let clean = Self.sanitizeURL(sanitizedURL)
        updateActive(for: spaceID) { rec in
            if rec.pageLoadFinishedAt == nil { rec.pageLoadFinishedAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "page_loaded", detail: clean)
    }

    func recordChatTransportMetadata(
        spaceID: UUID,
        transport: String,
        phase: String,
        durationMs: Int,
        statusCode: Int,
        ok: Bool
    ) {
        let cleanTransport = Self.sanitize(transport)
        let cleanPhase = Self.sanitize(phase)
        let ms = max(0, durationMs)
        updateActive(for: spaceID) { rec in
            rec.lastChatPhase = cleanPhase
            if rec.firstChatRequestAt == nil {
                rec.firstChatRequestAt = Date()
                rec.firstChatTransport = cleanTransport
            }
            switch cleanTransport {
            case "fetch":
                var m = rec.fetchMetrics ?? FetchMetrics()
                m.lastPhase = cleanPhase
                if statusCode > 0 && m.statusCode == nil { m.statusCode = statusCode }
                switch cleanPhase {
                case "fetch_headers":
                    if m.headersDurationMs == nil { m.headersDurationMs = ms }
                case "fetch_end", "fetch_cancel", "fetch_error":
                    if m.totalDurationMs == nil { m.totalDurationMs = ms }
                default:
                    break
                }
                rec.fetchMetrics = m

            case "sse":
                var m = rec.sseMetrics ?? SSEMetrics()
                m.lastPhase = cleanPhase
                if statusCode > 0 && m.statusCode == nil { m.statusCode = statusCode }
                switch cleanPhase {
                case "sse_headers", "fetch_headers":
                    if m.headersDurationMs == nil { m.headersDurationMs = ms }
                case "sse_first_chunk":
                    if m.firstChunkMs == nil { m.firstChunkMs = ms }
                case "sse_end", "sse_cancel", "sse_error":
                    if m.totalDurationMs == nil { m.totalDurationMs = ms }
                default:
                    break
                }
                rec.sseMetrics = m

            case "xhr":
                var m = rec.xhrMetrics ?? XHRMetrics()
                m.lastPhase = cleanPhase
                if statusCode > 0 && m.statusCode == nil { m.statusCode = statusCode }
                switch cleanPhase {
                case "xhr_headers":
                    if m.headersDurationMs == nil { m.headersDurationMs = ms }
                case "xhr_end", "xhr_cancel", "xhr_error":
                    if m.totalDurationMs == nil { m.totalDurationMs = ms }
                default:
                    break
                }
                rec.xhrMetrics = m

            case "websocket":
                var m = rec.webSocketMetrics ?? WebSocketMetrics()
                m.lastPhase = cleanPhase
                switch cleanPhase {
                case "ws_open":
                    if m.connectDurationMs == nil { m.connectDurationMs = ms }
                case "ws_close":
                    // ws_close 的 durationMs 为建连成功后的活跃连接时长 (tClose - tOpen)
                    m.connectionDurationMs = ms
                    if statusCode > 0 { m.closeCode = statusCode }
                    m.wasClean = ok
                case "ws_error":
                    if m.connectDurationMs == nil {
                        m.connectDurationMs = ms
                        m.connectionDurationMs = 0
                    } else {
                        m.connectionDurationMs = ms
                    }
                    m.wasClean = false
                default:
                    break
                }
                rec.webSocketMetrics = m

            default:
                break
            }
        }
        let codeLabel = cleanTransport == "websocket" ? "wsCode" : "status"
        logEvent(
            spaceID: spaceID,
            stage: "chat_\(cleanPhase)",
            detail: "transport=\(cleanTransport) \(codeLabel)=\(statusCode) ok=\(ok) ms=\(ms)"
        )
    }

    func recordError(spaceID: UUID?, category: String, code: Int? = nil, summary: String) {
        let cleanCategory = Self.sanitize(category)
        let cleanSummary = Self.sanitize(summary)
        if let spaceID {
            updateActive(for: spaceID) { rec in
                rec.errorCategory = cleanCategory
                rec.errorCode = code
                rec.errorSummary = cleanSummary
            }
        }
        logEvent(
            spaceID: spaceID,
            stage: "error",
            detail: "cat=\(cleanCategory) code=\(code.map(String.init) ?? "-") msg=\(cleanSummary)"
        )
    }

    func logEvent(spaceID: UUID?, stage: String, detail: String) {
        events.append(LifecycleEvent(
            id: UUID(),
            timestamp: Date(),
            spaceID: spaceID,
            stage: Self.sanitize(stage),
            detail: Self.sanitize(detail)
        ))
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
    }

    func clear() {
        switches.removeAll()
        events.removeAll()
        activeSwitchID = nil
    }

    /// 导出完全脱敏的结构化诊断报告（不含任何 Cookie/Token/API Key/聊天文本/URL Query）。
    func exportSanitizedReport() -> String {
        let fmt = ISO8601DateFormatter()
        var lines: [String] = ["# Kairo 空间切换与网络诊断报告（已脱敏）", "生成时间：\(fmt.string(from: Date()))", ""]
        lines.append("## 最近空间切换记录（\(switches.count)）")
        for rec in switches.reversed().prefix(15) {
            let fromStr = rec.fromSpaceID.map { String($0.uuidString.prefix(8)) } ?? "none"
            let toStr = String(rec.toSpaceID.uuidString.prefix(8))
            let totalMs = rec.pageLoadFinishedAt.map { Int($0.timeIntervalSince(rec.switchStartedAt) * 1000) }
            var channelParts: [String] = []
            if let fetch = rec.fetchMetrics {
                channelParts.append("fetch(hdrMs=\(fetch.headersDurationMs.map(String.init) ?? "-"),totalMs=\(fetch.totalDurationMs.map(String.init) ?? "-"),phase=\(fetch.lastPhase ?? "-"))")
            }
            if let sse = rec.sseMetrics {
                channelParts.append("sse(hdrMs=\(sse.headersDurationMs.map(String.init) ?? "-"),firstMs=\(sse.firstChunkMs.map(String.init) ?? "-"),totalMs=\(sse.totalDurationMs.map(String.init) ?? "-"),phase=\(sse.lastPhase ?? "-"))")
            }
            if let xhr = rec.xhrMetrics {
                channelParts.append("xhr(hdrMs=\(xhr.headersDurationMs.map(String.init) ?? "-"),totalMs=\(xhr.totalDurationMs.map(String.init) ?? "-"),phase=\(xhr.lastPhase ?? "-"))")
            }
            if let ws = rec.webSocketMetrics {
                channelParts.append("ws(connectMs=\(ws.connectDurationMs.map(String.init) ?? "-"),durMs=\(ws.connectionDurationMs.map(String.init) ?? "-"),closeCode=\(ws.closeCode.map(String.init) ?? "-"),phase=\(ws.lastPhase ?? "-"))")
            }
            let channelsSummary = channelParts.isEmpty ? "transport=-" : channelParts.joined(separator: " ")
            let errSummary = rec.errorSummary.map { "(\(Self.sanitize($0)))" } ?? ""
            lines.append("- [\(fmt.string(from: rec.switchStartedAt))] \(fromStr) -> \(toStr) | coreReused=\(rec.coreReused) state=\(rec.coreStateAtSwitch ?? "-") port=\(rec.coreListeningPort.map(String.init) ?? "-") reachable=\(rec.localPortReachable.map(String.init) ?? "-") health=\(rec.healthCheckPassed.map(String.init) ?? "-") pageMs=\(totalMs.map(String.init) ?? "-") \(channelsSummary) phase=\(rec.lastChatPhase ?? "-") err=\(rec.errorCategory ?? "none")\(errSummary)")
        }
        lines.append("")
        lines.append("## 最近生命周期事件（\(events.count)）")
        for ev in events.suffix(50) {
            let sid = ev.spaceID.map { String($0.uuidString.prefix(8)) } ?? "global"
            lines.append("- [\(fmt.string(from: ev.timestamp))] [\(sid)] \(Self.sanitize(ev.stage)): \(Self.sanitize(ev.detail))")
        }
        return lines.joined(separator: "\n")
    }

    /// 注入仅采集聊天/长连接阶段元数据（Fetch、SSE、XHR、WebSocket 四通道独立，含取消/中断与 WS tOpen 生命周期）的观测脚本；
    /// 绝不读取请求体、响应体文本、Headers、Cookie 或 Token。
    nonisolated static func metadataObserverScriptSource() -> String {
        """
        (function(){
          "use strict";
          if (window.__kairoDiagInstalled) { return; }
          window.__kairoDiagInstalled = true;
          function postMeta(transport, phase, ms, status, ok) {
            try {
              var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.kairoDiag;
              if (h && typeof h.postMessage === "function") {
                h.postMessage({
                  transport: String(transport || "unknown"),
                  phase: String(phase || "unknown"),
                  durationMs: Math.max(0, Math.round(ms || 0)),
                  statusCode: Number(status || 0),
                  ok: Boolean(ok)
                });
              }
            } catch (_) {}
          }
          function isLikelyChatEndpoint(urlStr) {
            try {
              var u = new URL(String(urlStr || ""), window.location.href);
              var p = (u.pathname || "").toLowerCase();
              return p.indexOf("chat") !== -1 || p.indexOf("conversation") !== -1
                  || p.indexOf("message") !== -1 || p.indexOf("completion") !== -1
                  || p.indexOf("graphql") !== -1 || p.indexOf("noise") !== -1
                  || p.indexOf("stream") !== -1 || p.indexOf("backend-api") !== -1;
            } catch (_) { return false; }
          }
          if (typeof window.fetch === "function") {
            var origFetch = window.fetch;
            window.fetch = new Proxy(origFetch, {
              apply: function(target, thisArg, args) {
                var input = args && args[0];
                var urlStr = (typeof input === "string") ? input : (input && input.url ? input.url : "");
                if (!isLikelyChatEndpoint(urlStr)) {
                  return Reflect.apply(target, thisArg, args);
                }
                var t0 = Date.now();
                postMeta("fetch", "fetch_start", 0, 0, true);
                return Reflect.apply(target, thisArg, args).then(function(resp) {
                  var ct = "";
                  try { ct = String((resp && resp.headers && resp.headers.get("content-type")) || "").toLowerCase(); } catch (_) {}
                  var isSSE = ct.indexOf("event-stream") !== -1;
                  var status = resp ? resp.status : 0;
                  var ok = resp ? resp.ok : false;
                  if (isSSE) {
                    postMeta("sse", "sse_headers", Date.now() - t0, status, ok);
                    if (resp && typeof resp.clone === "function") {
                      try {
                        var cloned = resp.clone();
                        if (cloned && cloned.body && typeof cloned.body.getReader === "function") {
                          var reader = cloned.body.getReader();
                          var sawFirst = false;
                          (function pump() {
                            reader.read().then(function(step) {
                              if (step && !step.done) {
                                if (!sawFirst) {
                                  sawFirst = true;
                                  postMeta("sse", "sse_first_chunk", Date.now() - t0, status, ok);
                                }
                                pump();
                              } else {
                                postMeta("sse", "sse_end", Date.now() - t0, status, ok);
                              }
                            }, function(err) {
                              var isAbort = err && err.name === "AbortError";
                              postMeta("sse", isAbort ? "sse_cancel" : "sse_error", Date.now() - t0, status, false);
                            });
                          })();
                        } else {
                          postMeta("sse", "sse_unobservable", Date.now() - t0, status, ok);
                        }
                      } catch (_) {
                        postMeta("sse", "sse_unobservable", Date.now() - t0, status, ok);
                      }
                    }
                  } else {
                    postMeta("fetch", "fetch_headers", Date.now() - t0, status, ok);
                    if (resp && typeof resp.clone === "function") {
                      try {
                        var clonedFetch = resp.clone();
                        if (clonedFetch && typeof clonedFetch.arrayBuffer === "function") {
                          clonedFetch.arrayBuffer().then(function() {
                            postMeta("fetch", "fetch_end", Date.now() - t0, status, ok);
                          }, function(err) {
                            var isAbort = err && err.name === "AbortError";
                            postMeta("fetch", isAbort ? "fetch_cancel" : "fetch_error", Date.now() - t0, status, false);
                          });
                        }
                      } catch (_) {}
                    }
                  }
                  return resp;
                }, function(err) {
                  var isAbort = err && err.name === "AbortError";
                  postMeta("fetch", isAbort ? "fetch_cancel" : "fetch_error", Date.now() - t0, 0, false);
                  throw err;
                });
              }
            });
          }
          if (typeof window.WebSocket === "function") {
            var OrigWS = window.WebSocket;
            window.WebSocket = new Proxy(OrigWS, {
              construct: function(target, args, newTarget) {
                var t0 = Date.now();
                var tOpen = 0;
                postMeta("websocket", "ws_start", 0, 0, true);
                var ws = Reflect.construct(target, args, newTarget);
                try {
                  ws.addEventListener("open", function() {
                    tOpen = Date.now();
                    postMeta("websocket", "ws_open", tOpen - t0, 101, true);
                  }, { once: true });
                  ws.addEventListener("close", function(ev) {
                    var code = (ev && typeof ev.code === "number") ? ev.code : 0;
                    var clean = ev ? Boolean(ev.wasClean) : false;
                    var activeMs = tOpen > 0 ? (Date.now() - tOpen) : 0;
                    postMeta("websocket", "ws_close", activeMs, code, clean);
                  }, { once: true });
                  ws.addEventListener("error", function() {
                    var durMs = tOpen > 0 ? (Date.now() - tOpen) : (Date.now() - t0);
                    postMeta("websocket", "ws_error", durMs, 0, false);
                  }, { once: true });
                } catch (_) {}
                return ws;
              }
            });
          }
          if (typeof window.XMLHttpRequest === "function") {
            var origOpen = XMLHttpRequest.prototype.open;
            var origSend = XMLHttpRequest.prototype.send;
            var trackedXHR = typeof WeakMap !== "undefined" ? new WeakMap() : null;
            XMLHttpRequest.prototype.open = new Proxy(origOpen, {
              apply: function(target, thisArg, args) {
                try {
                  if (trackedXHR && args && args.length >= 2 && isLikelyChatEndpoint(args[1])) {
                    trackedXHR.set(thisArg, { t0: 0, headersLogged: false, finished: false });
                  }
                } catch (_) {}
                return Reflect.apply(target, thisArg, args);
              }
            });
            XMLHttpRequest.prototype.send = new Proxy(origSend, {
              apply: function(target, thisArg, args) {
                try {
                  var meta = trackedXHR ? trackedXHR.get(thisArg) : null;
                  if (meta) {
                    meta.t0 = Date.now();
                    postMeta("xhr", "xhr_start", 0, 0, true);
                    thisArg.addEventListener("abort", function() {
                      if (!meta.finished) {
                        meta.finished = true;
                        postMeta("xhr", "xhr_cancel", Date.now() - meta.t0, thisArg.status || 0, false);
                      }
                    }, { once: true });
                    thisArg.addEventListener("readystatechange", function() {
                      try {
                        if (thisArg.readyState === 2 && !meta.headersLogged) {
                          meta.headersLogged = true;
                          postMeta("xhr", "xhr_headers", Date.now() - meta.t0, thisArg.status || 0, (thisArg.status >= 200 && thisArg.status < 400));
                        } else if (thisArg.readyState === 4 && !meta.finished) {
                          meta.finished = true;
                          var ok4 = thisArg.status >= 200 && thisArg.status < 400;
                          postMeta("xhr", ok4 ? "xhr_end" : "xhr_error", Date.now() - meta.t0, thisArg.status || 0, ok4);
                        }
                      } catch (_) {}
                    });
                  }
                } catch (_) {}
                return Reflect.apply(target, thisArg, args);
              }
            });
          }
        })();
        """
    }

    private func updateActive(for spaceID: UUID, _ mutate: (inout SwitchRecord) -> Void) {
        if let activeSwitchID,
           let idx = switches.lastIndex(where: { $0.id == activeSwitchID && $0.toSpaceID == spaceID }) {
            mutate(&switches[idx])
            return
        }
        if let idx = switches.lastIndex(where: { $0.toSpaceID == spaceID }) {
            mutate(&switches[idx])
        }
    }

    private func updateLatest(forFromOrTo spaceID: UUID, _ mutate: (inout SwitchRecord) -> Void) {
        if let idx = switches.lastIndex(where: { $0.fromSpaceID == spaceID || $0.toSpaceID == spaceID }) {
            mutate(&switches[idx])
        }
    }

    nonisolated static func sanitizeURL(_ raw: String) -> String {
        guard let url = URL(string: raw), let scheme = url.scheme, let host = url.host else {
            return "(non-http)"
        }
        let path = url.path.isEmpty ? "/" : String(url.path.prefix(64))
        return "\(scheme)://\(host)\(path)"
    }

    /// 深度脱敏文本：
    /// 1. 剥离任意内嵌 URL 的 userinfo (user:pass@)、query (?...) 与 fragment (#...)；
    /// 2. 脱敏 Bearer Token、常见 API Key（sk-/AIza/ghp_/xox*）；
    /// 3. 脱敏 token=/password=/cookie=/auth= 等键值对与 Authorization/Cookie 请求头。
    nonisolated static func sanitize(_ text: String) -> String {
        var out = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")

        if let urlRegex = try? NSRegularExpression(pattern: #"(?:https?|wss?)://[^\s"'<>()]+"#, options: [.caseInsensitive]) {
            let matches = urlRegex.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for m in matches.reversed() {
                guard let r = Range(m.range, in: out) else { continue }
                let rawURL = String(out[r])
                out.replaceSubrange(r, with: sanitizeURL(rawURL))
            }
        }

        out = replacingMatches(in: out, pattern: #"[A-Za-z0-9._%+-]+:[^\s/@]+@([A-Za-z0-9.-]+)"#, template: "[REDACTED]@$1")
        out = replacingMatches(in: out, pattern: #"(?i)\b(Bearer)\s+[A-Za-z0-9._~+/=-]+"#, template: "$1 [REDACTED]")
        out = replacingMatches(in: out, pattern: #"(?i)\b(Authorization|Cookie|Set-Cookie)\s*:\s*[^;\s]+"#, template: "$1: [REDACTED]")
        out = replacingMatches(in: out, pattern: #"\b(?:sk-[A-Za-z0-9_-]{8,}|AIza[A-Za-z0-9_-]{8,}|ghp_[A-Za-z0-9]{8,}|xox[a-zA-Z]-[A-Za-z0-9-]{8,})\b"#, template: "[REDACTED_KEY]")
        out = replacingMatches(in: out, pattern: #"(?i)\b(token|access_token|refresh_token|password|passwd|secret|cookie|auth|api_key|apikey|session_id)\s*=\s*[^\s&;\"']+"#, template: "$1=[REDACTED]")

        return String(out.prefix(160))
    }

    private nonisolated static func replacingMatches(in input: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }
}
