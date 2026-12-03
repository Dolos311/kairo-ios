import Foundation
import WebKit

/// 隐私安全的空间切换与网络请求生命周期诊断系统（v0.7.1）。
///
/// 严格脱敏边界：
/// - 绝不读取或记录请求体、响应体、Cookie、Authorization、API Key、Token、用户输入聊天内容、登录表单、完整请求头或 URL Query 参数；
/// - URL 一律裁剪为 `scheme://host/path`（最多保留 80 字符）；
/// - 诚实区分「响应头到达耗时」「SSE 首块到达耗时」与「SSE 流完整结束耗时」，绝不将响应头耗时冒充完整生成耗时。
@MainActor
final class SwitchDiagnostics: ObservableObject {
    static let shared = SwitchDiagnostics()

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

        // P1: 分阶段诚实记录聊天/长连接元数据
        var firstChatRequestAt: Date?
        var firstChatTransport: String?
        var firstChatHeadersDurationMs: Int?
        var firstSSEFirstChunkMs: Int?
        var firstSSETotalDurationMs: Int?
        var firstChatStatusCode: Int?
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
            rec.healthCheckSummary = sanitize(summary)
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
        updateActive(for: spaceID) { rec in
            if rec.firstRequestAt == nil { rec.firstRequestAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "first_request", detail: sanitizeURL(sanitizedURL))
    }

    func markPageLoadFinished(spaceID: UUID, sanitizedURL: String) {
        updateActive(for: spaceID) { rec in
            if rec.pageLoadFinishedAt == nil { rec.pageLoadFinishedAt = Date() }
        }
        logEvent(spaceID: spaceID, stage: "page_loaded", detail: sanitizeURL(sanitizedURL))
    }

    func recordChatTransportMetadata(
        spaceID: UUID,
        transport: String,
        phase: String,
        durationMs: Int,
        statusCode: Int,
        ok: Bool
    ) {
        let cleanTransport = sanitize(transport)
        let cleanPhase = sanitize(phase)
        let ms = max(0, durationMs)
        updateActive(for: spaceID) { rec in
            rec.lastChatPhase = cleanPhase
            if rec.firstChatRequestAt == nil {
                rec.firstChatRequestAt = Date()
                rec.firstChatTransport = cleanTransport
            }
            if statusCode > 0 && rec.firstChatStatusCode == nil {
                rec.firstChatStatusCode = statusCode
            }
            switch cleanPhase {
            case "fetch_headers", "xhr_headers", "ws_open":
                if rec.firstChatHeadersDurationMs == nil { rec.firstChatHeadersDurationMs = ms }
            case "sse_first_chunk":
                if rec.firstSSEFirstChunkMs == nil { rec.firstSSEFirstChunkMs = ms }
            case "sse_end", "xhr_end":
                if rec.firstSSETotalDurationMs == nil { rec.firstSSETotalDurationMs = ms }
            default:
                break
            }
        }
        logEvent(
            spaceID: spaceID,
            stage: "chat_\(cleanPhase)",
            detail: "transport=\(cleanTransport) status=\(statusCode) ok=\(ok) ms=\(ms)"
        )
    }

    func recordError(spaceID: UUID?, category: String, code: Int? = nil, summary: String) {
        if let spaceID {
            updateActive(for: spaceID) { rec in
                rec.errorCategory = sanitize(category)
                rec.errorCode = code
                rec.errorSummary = sanitize(summary)
            }
        }
        logEvent(
            spaceID: spaceID,
            stage: "error",
            detail: "cat=\(sanitize(category)) code=\(code.map(String.init) ?? "-") msg=\(sanitize(summary))"
        )
    }

    func logEvent(spaceID: UUID?, stage: String, detail: String) {
        events.append(LifecycleEvent(
            id: UUID(),
            timestamp: Date(),
            spaceID: spaceID,
            stage: sanitize(stage),
            detail: sanitize(detail)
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

    /// 导出完全脱敏的结构化诊断报告（不含任何 Cookie/Token/聊天文本/URL Query）。
    func exportSanitizedReport() -> String {
        let fmt = ISO8601DateFormatter()
        var lines: [String] = ["# Kairo 空间切换与网络诊断报告（已脱敏）", "生成时间：\(fmt.string(from: Date()))", ""]
        lines.append("## 最近空间切换记录（\(switches.count)）")
        for rec in switches.reversed().prefix(15) {
            let fromStr = rec.fromSpaceID.map { String($0.uuidString.prefix(8)) } ?? "none"
            let toStr = String(rec.toSpaceID.uuidString.prefix(8))
            let totalMs = rec.pageLoadFinishedAt.map { Int($0.timeIntervalSince(rec.switchStartedAt) * 1000) }
            lines.append("- [\(fmt.string(from: rec.switchStartedAt))] \(fromStr) -> \(toStr) | coreReused=\(rec.coreReused) state=\(rec.coreStateAtSwitch ?? "-") port=\(rec.coreListeningPort.map(String.init) ?? "-") reachable=\(rec.localPortReachable.map(String.init) ?? "-") health=\(rec.healthCheckPassed.map(String.init) ?? "-") pageMs=\(totalMs.map(String.init) ?? "-") transport=\(rec.firstChatTransport ?? "-") headersMs=\(rec.firstChatHeadersDurationMs.map(String.init) ?? "-") sseFirstMs=\(rec.firstSSEFirstChunkMs.map(String.init) ?? "-") sseTotalMs=\(rec.firstSSETotalDurationMs.map(String.init) ?? "-") phase=\(rec.lastChatPhase ?? "-") err=\(rec.errorCategory ?? "none")")
        }
        lines.append("")
        lines.append("## 最近生命周期事件（\(events.count)）")
        for ev in events.suffix(50) {
            let sid = ev.spaceID.map { String($0.uuidString.prefix(8)) } ?? "global"
            lines.append("- [\(fmt.string(from: ev.timestamp))] [\(sid)] \(ev.stage): \(ev.detail)")
        }
        return lines.joined(separator: "\n")
    }

    /// 注入仅采集聊天/长连接阶段元数据（请求开始、响应头、SSE 首块/结束/异常、WS 建立/关闭/异常、XHR 兼容）的观测脚本；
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
                  postMeta(isSSE ? "sse" : "fetch", "fetch_headers", Date.now() - t0, status, ok);
                  if (isSSE && resp && typeof resp.clone === "function") {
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
                          }, function() {
                            postMeta("sse", "sse_error", Date.now() - t0, status, false);
                          });
                        })();
                      } else {
                        postMeta("sse", "sse_unobservable", Date.now() - t0, status, ok);
                      }
                    } catch (_) {
                      postMeta("sse", "sse_unobservable", Date.now() - t0, status, ok);
                    }
                  }
                  return resp;
                }, function(err) {
                  postMeta("fetch", "fetch_error", Date.now() - t0, 0, false);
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
                postMeta("websocket", "ws_start", 0, 0, true);
                var ws = Reflect.construct(target, args, newTarget);
                try {
                  ws.addEventListener("open", function() {
                    postMeta("websocket", "ws_open", Date.now() - t0, 101, true);
                  }, { once: true });
                  ws.addEventListener("close", function(ev) {
                    var code = (ev && typeof ev.code === "number") ? ev.code : 0;
                    var clean = ev ? Boolean(ev.wasClean) : false;
                    postMeta("websocket", "ws_close", Date.now() - t0, code, clean);
                  }, { once: true });
                  ws.addEventListener("error", function() {
                    postMeta("websocket", "ws_error", Date.now() - t0, 0, false);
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
                    trackedXHR.set(thisArg, { t0: 0, headersLogged: false });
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
                    thisArg.addEventListener("readystatechange", function() {
                      try {
                        if (thisArg.readyState === 2 && !meta.headersLogged) {
                          meta.headersLogged = true;
                          postMeta("xhr", "xhr_headers", Date.now() - meta.t0, thisArg.status || 0, (thisArg.status >= 200 && thisArg.status < 400));
                        } else if (thisArg.readyState === 4) {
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

    private func sanitizeURL(_ raw: String) -> String {
        guard let url = URL(string: raw), let scheme = url.scheme, let host = url.host else {
            return "(non-http)"
        }
        let path = url.path.isEmpty ? "/" : String(url.path.prefix(64))
        return "\(scheme)://\(host)\(path)"
    }

    private func sanitize(_ text: String) -> String {
        String(text.replacingOccurrences(of: "\n", with: " ").prefix(120))
    }
}
