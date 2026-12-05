import Foundation

/// 指纹能力边界分类与页面自检矩阵。
///
/// 诚实标注每项指纹/防泄漏能力在当前 iOS WKWebView 架构中的真实边界，
/// 绝不虚报“已彻底伪装”，也不制造互相矛盾的伪造参数。
enum FingerprintAudit {
    enum CapabilityTier: String, Codable, CaseIterable {
        case nativeReal = "原生真实值"
        case publicAPI = "公开 API 可修改"
        case jsLimited = "JS 有限修改"
        case unmodifiable = "当前架构无法可靠修改"
        case requiresLiveWebView = "需页面实时验证"
    }

    struct CapabilityItem: Identifiable {
        var id: String { name }
        let name: String
        let tier: CapabilityTier
        let detail: String
    }

    struct LiveMismatch: Identifiable {
        var id: String { field }
        let field: String
        let expected: String
        let actual: String
    }

    static let capabilityMatrix: [CapabilityItem] = [
        CapabilityItem(name: "User-Agent", tier: .publicAPI, detail: "采用本地标准化兼容模板（默认 WKWebView 模式，可选独立 Safari 模板），不采集真机 UA 也不从系统版本推导 Safari 版本"),
        CapabilityItem(name: "navigator.platform / vendor", tier: .jsLimited, detail: "Proxy getter 覆盖主文档与子帧；固定 Apple iPhone"),
        CapabilityItem(name: "navigator.userAgentData", tier: .nativeReal, detail: "Safari/WebKit 原生不存在该属性，刻意不伪造"),
        CapabilityItem(name: "navigator.language / languages", tier: .jsLimited, detail: "JS 固定为 en-US；首页导航附加 Accept-Language，但子资源请求头受 WKWebView 限制"),
        CapabilityItem(name: "时区与 Intl.DateTimeFormat", tier: .jsLimited, detail: "按空间归属地 IANA 时区动态计算夏令时偏移"),
        CapabilityItem(name: "屏幕尺寸 (screen.width/height)", tier: .jsLimited, detail: "与真机点数几何匹配；innerWidth/innerHeight 保留真实布局"),
        CapabilityItem(name: "window.devicePixelRatio", tier: .nativeReal, detail: "保留真机 DPR，避免与 CSS 媒体查询矛盾"),
        CapabilityItem(name: "WebGL 厂商/渲染器", tier: .jsLimited, detail: "固定 Apple Inc. / Apple GPU，数值上限保留真机"),
        CapabilityItem(name: "Canvas / AudioContext", tier: .jsLimited, detail: "可选开启按空间 UUID 确定性 1-bit 微扰（默认关闭以兼容 Turnstile）"),
        CapabilityItem(name: "DOMRect 几何 API", tier: .nativeReal, detail: "保留 WebKit 原生几何与 DOMRectList 返回类型，不做坐标微扰"),
        CapabilityItem(name: "hardwareConcurrency / maxTouchPoints", tier: .jsLimited, detail: "按真实 iPhone 原型成套生成，不单独乱拼"),
        CapabilityItem(name: "deviceMemory", tier: .nativeReal, detail: "Safari 原生不暴露 navigator.deviceMemory，仅作原型元数据展示"),
        CapabilityItem(name: "WebRTC / WebTransport / WebAuthn", tier: .jsLimited, detail: "主文档与子帧默认阻断/拒绝，防止绕过代理泄漏"),
        CapabilityItem(name: "Geolocation / Battery / Sensors", tier: .jsLimited, detail: "默认拒绝 GPS、删除 getBattery、拒绝运动传感器权限"),
        CapabilityItem(name: "Worker / SharedWorker / ServiceWorker", tier: .unmodifiable, detail: "iOS WKWebView 公开 API 无法向 Worker 线程注入 WKUserScript"),
        CapabilityItem(name: "底层 TLS / HTTP2 / QUIC 指纹", tier: .nativeReal, detail: "WebKit 网络栈原生特征（与真实 iOS Safari 一致）"),
        CapabilityItem(name: "系统 VPN (utun) 二次转发", tier: .unmodifiable, detail: "iOS 系统级路由强制接管；只能检测并提醒关闭系统 VPN"),
    ]

    /// 生成供 WKWebView 运行的指纹预期 vs 实际比对脚本。
    static func liveSelfCheckScriptSource() -> String {
        """
        (function(){
          var protoThrows = false;
          try { var _ = Navigator.prototype.userAgent; } catch (e) { protoThrows = (e instanceof TypeError); }
          var dtfOk = (Intl.DateTimeFormat.prototype.constructor === Intl.DateTimeFormat);
          var glVendor = "";
          var glRenderer = "";
          try {
            var c = document.createElement("canvas");
            var gl = c.getContext("webgl") || c.getContext("experimental-webgl");
            if (gl) {
              var ext = gl.getExtension("WEBGL_debug_renderer_info");
              if (ext) {
                glVendor = String(gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) || "");
                glRenderer = String(gl.getParameter(ext.UNMASKED_RENDERER_WEBGL) || "");
              }
            }
          } catch (_) {}
          return JSON.stringify({
            userAgent: navigator.userAgent,
            platform: navigator.platform,
            language: navigator.language,
            languages: navigator.languages,
            timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
            screenWidth: screen.width,
            screenHeight: screen.height,
            colorDepth: screen.colorDepth,
            hardwareConcurrency: navigator.hardwareConcurrency,
            maxTouchPoints: navigator.maxTouchPoints,
            webGLVendor: glVendor,
            webGLRenderer: glRenderer,
            protoThrows: protoThrows,
            dtfOk: dtfOk,
            webrtc: typeof window.RTCPeerConnection,
            webtransport: typeof window.WebTransport,
            battery: typeof navigator.getBattery,
            globalPrivacyControl: Boolean(navigator.globalPrivacyControl)
          });
        })();
        """
    }

    static func compare(jsonString: String, expected profile: FingerprintProfile) -> [LiveMismatch] {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [LiveMismatch(field: "JSON", expected: "有效自检响应", actual: "解析失败")]
        }
        var out: [LiveMismatch] = []
        func checkString(_ key: String, _ exp: String) {
            let act = obj[key] as? String ?? ""
            if act != exp { out.append(LiveMismatch(field: key, expected: exp, actual: act)) }
        }
        func checkInt(_ key: String, _ exp: Int) {
            let act = obj[key] as? Int ?? -1
            if act != exp { out.append(LiveMismatch(field: key, expected: "\(exp)", actual: "\(act)")) }
        }
        checkString("userAgent", profile.userAgent)
        checkString("platform", profile.platform)
        checkString("language", profile.language)
        checkString("timeZone", profile.timeZoneID)
        checkInt("screenWidth", profile.screenWidth)
        checkInt("screenHeight", profile.screenHeight)
        checkInt("colorDepth", profile.colorDepth)
        checkInt("hardwareConcurrency", profile.hardwareConcurrency)
        checkInt("maxTouchPoints", profile.maxTouchPoints)
        if let glV = obj["webGLVendor"] as? String, !glV.isEmpty, glV != profile.webGLVendor {
            out.append(LiveMismatch(field: "webGLVendor", expected: profile.webGLVendor, actual: glV))
        }
        if let glR = obj["webGLRenderer"] as? String, !glR.isEmpty, glR != profile.webGLRenderer {
            out.append(LiveMismatch(field: "webGLRenderer", expected: profile.webGLRenderer, actual: glR))
        }
        if (obj["protoThrows"] as? Bool) != true {
            out.append(LiveMismatch(field: "Navigator.prototype", expected: "TypeError", actual: "未触发原生非法调用报错"))
        }
        if (obj["dtfOk"] as? Bool) != true {
            out.append(LiveMismatch(field: "Intl.DateTimeFormat", expected: "constructor 一致", actual: "异常"))
        }
        if (obj["webtransport"] as? String) != "undefined" {
            out.append(LiveMismatch(field: "WebTransport", expected: "undefined", actual: obj["webtransport"] as? String ?? "-"))
        }
        if (obj["battery"] as? String) != "undefined" {
            out.append(LiveMismatch(field: "navigator.getBattery", expected: "undefined", actual: obj["battery"] as? String ?? "-"))
        }
        if profile.webRTCBlocked, (obj["webrtc"] as? String) != "undefined" {
            out.append(LiveMismatch(field: "RTCPeerConnection", expected: "undefined", actual: obj["webrtc"] as? String ?? "-"))
        }
        if (obj["globalPrivacyControl"] as? Bool) != true {
            out.append(LiveMismatch(field: "globalPrivacyControl", expected: "true", actual: String(describing: obj["globalPrivacyControl"])))
        }
        let actualUA = obj["userAgent"] as? String ?? ""
        switch profile.userAgentKind {
        case .safari:
            if !actualUA.contains("Version/") || !actualUA.contains("Safari/") {
                out.append(LiveMismatch(field: "userAgentKind", expected: "Safari UA (Version/ + Safari/)", actual: actualUA))
            }
        case .wkWebView:
            if actualUA.contains("Version/") || actualUA.contains("Safari/") {
                out.append(LiveMismatch(field: "userAgentKind", expected: "WKWebView UA (no Version/ or Safari/)", actual: actualUA))
            }
        }
        return out
    }
}
