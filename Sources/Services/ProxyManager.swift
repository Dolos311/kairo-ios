import Foundation
import Darwin
import Network
import WebKit

/// Per-Space network, fail-closed.
///
/// Yes, this works on iOS — no system TUN, no Packet Tunnel entitlement.
/// iOS 17+ has a public, per-data-store proxy API:
/// `WKWebsiteDataStore.proxyConfigurations` (`[Network.ProxyConfiguration]`).
/// Every Space already owns its own `WKWebsiteDataStore(forIdentifier:)`,
/// so every Space gets its own proxy configuration on its own store.
/// That is the same API every proxy browser on iOS is built on
/// (Psylo, Onion Browser, and the ldjx7 original on macOS, which calls
/// `setProxyConfigurations:` with an HTTP CONNECT config and
/// `failover_allowed = false`).
///
/// How a Space goes online (v0.2):
/// 1. The user imports a subscription (Clash YAML, sing-box JSON, or a
///    base64 node list) over HTTPS only. Nodes are stored encrypted;
///    the subscription URL itself is a secret — never logged, never
///    synced in a bundle with cookies.
/// 2. One node is pinned per Space (hash of the Space id, like the
///    ldjx7 proxy pool). Failover only after 2 failures, then a 60s
///    cooldown — never silently hop nodes, or the egress IP changes
///    mid-session and the account looks shared.
/// 3. If the node is a plain HTTP CONNECT or SOCKS5 proxy, the Space's
///    data store points straight at it — no local listener, no core.
/// 4. If the node is VMess / VLESS / Trojan / Shadowsocks / Hysteria,
///    it needs an in-process core (v0.3: Libclash / libbox) listening on
///    a per-Space local port (127.0.0.1:18001, 18002, …). The store then
///    points at that local listener. iOS cannot launch a mihomo sidecar
///    as a child process — the core must run in-process, not as a TUN.
/// 5. The WebView is created only after the proxy is set and a health
///    check passes. Any failure leaves the Space OFFLINE. Never direct.
///
/// What this is NOT: a system VPN. It does not tunnel other apps.
/// That is deliberate — only Muse traffic leaves through the Space's
/// node, and only one Space is active at a time, so iOS's
/// one-tunnel-at-a-time limit never bites. A system TUN is the
/// alternative, and it needs the `packet-tunnel-provider` entitlement;
/// per-Space proxy does not.
/// Subscription tokens must never be forwarded to a different host or
/// downgraded to HTTP during an automatic redirect.
final class SubscriptionRedirectGuard: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let allowedHost: String
    private let allowedPort: Int
    private let maximumBytes: Int64
    private let lock = NSLock()
    private var rejected = false
    private var oversize = false

    init(allowedHost: String, allowedPort: Int?, maximumBytes: Int64) {
        self.allowedHost = allowedHost.lowercased()
        self.allowedPort = allowedPort ?? 443
        self.maximumBytes = maximumBytes
    }

    var didRejectRedirect: Bool {
        lock.lock()
        defer { lock.unlock() }
        return rejected
    }

    var didRejectOversize: Bool {
        lock.lock()
        defer { lock.unlock() }
        return oversize
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten > maximumBytes else { return }
        lock.lock()
        oversize = true
        lock.unlock()
        downloadTask.cancel()
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}

    func validateRedirectRequest(_ request: URLRequest) -> URLRequest? {
        guard let destination = request.url,
              destination.scheme?.lowercased() == "https",
              destination.host?.lowercased() == allowedHost,
              (destination.port ?? 443) == allowedPort,
              destination.user == nil,
              destination.password == nil else {
            lock.lock()
            rejected = true
            lock.unlock()
            return nil
        }
        return request
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(validateRedirectRequest(request))
    }
}

@MainActor
enum ProxyManager {
    static let maximumSubscriptionBytes = 10 * 1024 * 1024

    static func validateSubscriptionPayloadSize(_ byteCount: Int) throws {
        guard byteCount > 0 else { throw ProxyError.subscriptionFetchFailed }
        guard byteCount <= maximumSubscriptionBytes else { throw ProxyError.subscriptionTooLarge }
    }

    /// 失败要说得出原因：以前健康检查只返回 true/false，
    /// 浏览器离线只显示一句“代理没准备好”，测速只显示“超时”，
    /// 根本不知道是内核没起来、节点不通还是网站本身的问题。
    enum ProxyError: Error, LocalizedError {
        case noProxyConfigured
        case unsupportedRegion(String)
        case coherenceFailed
        case proxyUnreachable(String)
        case insecureSubscriptionURL
        case subscriptionFetchFailed
        case subscriptionHTTPStatus(Int)
        case subscriptionTooLarge
        case subscriptionRedirectedInsecurely
        case subscriptionParseFailed
        case nodeNeedsCore

        var errorDescription: String? {
            switch self {
            case .noProxyConfigured: return "代理是关闭的，打开代理后才能联网。"
            case .unsupportedRegion(let reason): return reason
            case .coherenceFailed: return "指纹和代理国家对不上，这个空间保持离线。"
            case .proxyUnreachable(let detail): return "代理没准备好：\(detail)"
            case .insecureSubscriptionURL: return "订阅链接必须是 https。"
            case .subscriptionFetchFailed: return "订阅拉取失败，检查链接和网络。"
            case .subscriptionHTTPStatus(let status): return "订阅服务器返回 HTTP \(status)。"
            case .subscriptionTooLarge: return "订阅内容超过 10 MB，已停止导入。"
            case .subscriptionRedirectedInsecurely: return "订阅重定向到了非 HTTPS 地址，已阻止导入。"
            case .subscriptionParseFailed: return "订阅解析失败：里面没有能认出来的节点。"
            case .nodeNeedsCore: return "这个节点需要内核。"
            }
        }
    }

    // MARK: - Applying a Space's proxy to its data store

    /// Set the Space's proxy on its own WKWebsiteDataStore, then verify it.
    /// Throws on any failure; the caller must show the offline view.
    static func apply(space: Space, to dataStore: WKWebsiteDataStore) async throws {
        // 代理开关是关的，或者没配节点——这个空间保持离线，不会直连。
        guard space.proxyEnabled, space.proxy.kind != .none else { throw ProxyError.noProxyConfigured }
        if let reason = AIRegionPolicy.blockedReason(for: space.proxy.country) {
            throw ProxyError.unsupportedRegion(reason)
        }
        guard AIRegionPolicy.isSupportedFingerprint(
            timeZoneID: space.fingerprint.timeZoneID,
            locale: space.fingerprint.locale,
            language: space.fingerprint.language
        ) else {
            throw ProxyError.unsupportedRegion("指纹时区或语言属于 AI 不支持地区，已拦截")
        }
        guard space.fingerprint.isCoherent(with: space.proxy.country) else {
            throw ProxyError.coherenceFailed
        }
        // 先记下旧配置：健康检查不过就恢复，别留一个死端口在数据仓库里。
        // 以前检查失败也抛错，但端口已经配上去了，浏览器照常建出来，
        // 指着一个没人监听的端口一直黑屏，还不报错（v0.3.12 真机）。
        let previous = dataStore.proxyConfigurations
        dataStore.proxyConfigurations = try proxyConfigurations(for: space.proxy)
        // 健康检查走这个空间自己的 AI 首页：Muse 空间查 muse.ai，
        // ChatGPT 空间查 chatgpt.com，各查各的。
        if let failure = await healthCheckFailure(proxy: space.proxy, urlString: space.homepageURL) {
            dataStore.proxyConfigurations = previous
            throw ProxyError.proxyUnreachable(failure)
        }
    }

    static func proxyConfigurations(for config: ProxyConfig) throws -> [ProxyConfiguration] {
        let config = config.resolvedForRuntime()
        switch config.kind {
        case .none:
            throw ProxyError.noProxyConfigured
        case .local:
            // In-process core / bridge listener (unified active listener port).
            let targetPort = (config.localPort == CoreManager.testPort) ? CoreManager.testPort : CoreManager.spacePort
            guard let nwPort = Self.nwPort(targetPort) else {
                throw ProxyError.noProxyConfigured
            }
            var proxy = ProxyConfiguration(
                httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: nwPort),
                tlsOptions: nil
            )
            proxy.allowFailover = false
            return [proxy]
        case .http:
            guard let host = config.host, let port = config.port, let nwPort = Self.nwPort(port) else {
                throw ProxyError.noProxyConfigured
            }
            var proxy = ProxyConfiguration(
                httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(host), port: nwPort),
                tlsOptions: nil
            )
            proxy.allowFailover = false
            if let user = config.username, let pass = config.password {
                proxy.applyCredential(username: user, password: pass)
            }
            return [proxy]
        case .socks5:
            guard let host = config.host, let port = config.port, let nwPort = Self.nwPort(port) else {
                throw ProxyError.noProxyConfigured
            }
            var proxy = ProxyConfiguration(
                socksv5Proxy: .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            )
            proxy.allowFailover = false
            if let user = config.username, let pass = config.password {
                proxy.applyCredential(username: user, password: pass)
            }
            return [proxy]
        }
    }

    /// 端口转 NWEndpoint.Port：超范围就返回 nil，调用方当“没配好”处理。
    /// 以前这里是 `NWEndpoint.Port(rawValue: UInt16(port))!`——
    /// 端口是订阅里来的，没验过范围；port 小于 0、大于 65535
    /// 会让 UInt16(port) 直接 trap，port 是 0 会让 `!` 崩掉
    /// （2026-12-03 审计出来的真 bug，只影响 HTTP / SOCKS5 直连节点，
    /// 协议节点走本地端口，本来就是安全的）。
    enum ProxyBindingVerification: Equatable, Sendable {
        case verified(String)
        case unconfirmed(String)
        case mismatch(String)
    }

    /// 基于 Network.ProxyConfiguration 公开 API 的真实能力边界核实代理绑定：
    /// 1. 仅使用公开可读字段（配置数量、allowFailover、matchDomains、excludedDomains）做确定性 .mismatch 判定；
    /// 2. 不得使用 debugDescription 判定 .mismatch 或假装验证协议类型/主机/端口，debugDescription 仅作辅助诊断备注；
    /// 3. 因公开 API 无法读取协议类型、目标主机与端口，公开字段全部通过时诚实返回 .unconfirmed（由 Sentinel 映射为 .unknown）。
    static func verifyProxyConfigurations(
        actual: [ProxyConfiguration],
        expected: [ProxyConfiguration]?,
        proxy: ProxyConfig
    ) -> ProxyBindingVerification {
        guard proxy.kind != .none else {
            return .mismatch("空间代理类型为 none，不应存在有效代理绑定")
        }
        guard let expected, !expected.isEmpty else {
            return .mismatch("无法构建预期 ProxyConfiguration（代理参数不完整）")
        }
        guard !actual.isEmpty else {
            return .mismatch("WebKit 数据仓库代理绑定为空")
        }
        guard actual.count == expected.count else {
            return .mismatch("代理配置数量不一致（实际 \(actual.count)，预期 \(expected.count)）")
        }
        guard actual.allSatisfy({ !$0.allowFailover }) else {
            return .mismatch("检测到 allowFailover 未禁用，存在直连回退风险")
        }
        for (act, exp) in zip(actual, expected) {
            if act.matchDomains != exp.matchDomains || act.excludedDomains != exp.excludedDomains {
                return .mismatch("代理域名作用域（matchDomains / excludedDomains）与预期不一致")
            }
        }
        let diagDiff = zip(actual, expected).contains { $0.0.debugDescription != $0.1.debugDescription }
        let diagNote = diagDiff ? "（辅助诊断提示内部描述存在差异，但公开 API 无法确认）" : ""
        return .unconfirmed("已通过公开 API 核实数量(\(actual.count))、allowFailover=false 及域名作用域；公开 API 无法读取协议类型/主机/端口\(diagNote)")
    }

    private static func nwPort(_ port: Int) -> NWEndpoint.Port? {
        guard port > 0, port <= 65535 else { return nil }
        return NWEndpoint.Port(rawValue: UInt16(port))
    }

    // MARK: - Health check (fail-closed)

    /// GET 这个空间自己的 AI 首页 through the Space's own proxy.
    /// No proxy, no load. A failed check means offline —
    /// the WebView is never created direct.
    /// 成功返回 nil；失败返回原因（节点不通 / 超时 / 状态码），
    /// 调用方直接显示给用户，别只写一句“没准备好”。
    static func healthCheckFailure(proxy: ProxyConfig, urlString: String) async -> String? {
        guard let configs = try? proxyConfigurations(for: proxy), !configs.isEmpty else { return "代理没有配好" }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.proxyConfigurations = configs
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = 10
        sessionConfig.timeoutIntervalForResource = 12
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: urlString) else { return "检查地址写错了" }
        var request = URLRequest(url: url)
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        do {
            let (_, response) = try await session.data(for: request)
            guard let code = (response as? HTTPURLResponse)?.statusCode else { return "没有拿到响应" }
            // ChatGPT / Claude 等受 Cloudflare 保护的站点对裸 URLSession 常返回 403 或 302 跳转，
            // 只要收到 2xx–4xx（非 407 代理认证失败）即证明代理隧道与目标站点 TLS 通路正常。
            if code == 407 { return "代理认证失败（407）" }
            return (200...499).contains(code) ? nil : "网站或网关返回异常（\(code)）"
        } catch {
            // 经进程内内核（.local）时，本地监听口是通的（测速刚走过它），
            // -1004 的意思就是“节点连不上这个网站”，不是“连不上节点服务器”——
            // 以前那个文案把责任推给了节点服务器，节点明明是通的，误导人
            // （v0.3.12 真机）。直连代理（.http / .socks5）不改，-1004
            // 在那儿可能是代理服务器本身不通，旧文案是对的。
            if proxy.kind == .local,
               let urlError = error as? URLError,
               urlError.code == .cannotConnectToHost,
               let host = url.host {
                return "代理连不上 \(host)"
            }
            return describeURLError(error)
        }
    }

    /// 把 URLSession 的错误翻译成人话：超时就是超时，拒连就是拒连。

    struct IPSourceFinding: Identifiable, Sendable, Equatable {
        let sourceName: String
        let ip: String?
        let countryCode: String?
        let city: String?
        let timeZoneID: String?
        let asnOrg: String?
        let asnType: String?
        let latencyMs: Int?
        let isProxyOrHosting: Bool
        let isTor: Bool
        let errorNote: String?
        var id: String { sourceName }

        init(sourceName: String, ip: String?, countryCode: String?, city: String?, timeZoneID: String?, asnOrg: String?, asnType: String?, latencyMs: Int?, isProxyOrHosting: Bool, isTor: Bool, errorNote: String? = nil) {
            self.sourceName = sourceName
            self.ip = ip
            self.countryCode = countryCode
            self.city = city
            self.timeZoneID = timeZoneID
            self.asnOrg = asnOrg
            self.asnType = asnType
            self.latencyMs = latencyMs
            self.isProxyOrHosting = isProxyOrHosting
            self.isTor = isTor
            self.errorNote = errorNote
        }
    }

    struct IPPurityReport: Sendable, Equatable {
        let exitIP: String?
        let countryCode: String?
        let city: String?
        let timeZoneID: String?
        let asnOrg: String?
        let findings: [IPSourceFinding]
        let blockedReason: String?
        let riskWarnings: [String]

        var isAllowed: Bool { blockedReason == nil && exitIP != nil }

        /// 0–100 可解释纯净度评分（严格区分原生家宽与机房/商业 ASN，不虚高 100 分）
        var purityScore: Int {
            guard isAllowed else { return 0 }
            var score = 100
            if riskWarnings.contains("代理/机房标记") { score -= 30 }
            if riskWarnings.contains("机房/云主机 ASN") { score -= 25 }
            if riskWarnings.contains("商业/非典型家宽 ASN") { score -= 18 }
            if riskWarnings.contains("多源地区冲突") { score -= 35 }
            let missingSources = max(0, 4 - findings.count)
            score -= missingSources * 5
            return max(10, score)
        }

        var riskLevelText: String {
            guard isAllowed else { return "高风险（已拦截）" }
            if purityScore >= 85 { return "高纯净 · 低风险（\(purityScore)分）" }
            if purityScore >= 60 { return "中等风险 · 可用（\(purityScore)分）" }
            return "较高风险 · 建议换节点（\(purityScore)分）"
        }

        var summaryText: String {
            let cc = countryCode ?? "??"
            let ipText = exitIP ?? "未知IP"
            if let blockedReason {
                return "\(cc) · \(ipText) · 已拦截（\(blockedReason)）"
            }
            if riskWarnings.isEmpty {
                return "\(cc) · \(ipText) · 多源纯净"
            }
            return "\(cc) · \(ipText) · \(riskWarnings.joined(separator: " / "))"
        }
    }

    private static let residentialISPKeywords: [String] = [
        "comcast", "verizon", "at&t", "t-mobile", "charter", "spectrum", "cox",
        "frontier", "centurylink", "lumen", "softbank", "kddi", "ntt", "docomo",
        "rakuten", "biglobe", "nifty", "sonet", "iij", "bt ", "british telecom",
        "vodafone", "virgin media", "sky ", "deutsche telekom", "orange", "telefonica",
        "singtel", "starhub", "m1 ", "chunghwa", "hinet", "taiwan mobile", "fareastone",
        "rogers", "bell ", "telus", "shaw", "telstra", "optus", "kt ", "sk broadband", "lg uplus"
    ]

    private static let datacenterKeywords: [String] = [
        "amazon", "aws", "google", "digitalocean", "vultr", "linode",
        "akamai", "oracle", "microsoft", "azure", "hetzner", "ovh",
        "alibaba", "aliyun", "tencent", "m247", "datacamp", "choopa",
        "leaseweb", "contabo", "scaleway", "zenlayer", "psychz", "cogent",
        "cloudflare", "hosting", "server", "vps", "cloud", "datacenter",
        "colocation", "colo", "gcore", "cdn77", "cherry servers", "it7", "quadranet", "sharktech"
    ]

    private static let commercialKeywords: [String] = [
        "llc", "inc", "ltd", "corp", "gmbh", "network", "solutions",
        "technologies", "systems", "compute", "transit", "bgp", "fiber", "ai "
    ]

    /// 多源聚合 IP 纯净度与归属地核验（严格走空间代理，绝不直连）。
    /// 并行查询 Cloudflare Trace / ipwho.is / ipinfo.io / FreeIPAPI，
    /// 任意来源命中受限地区（CN/HK/MO/RU等）、Tor 或多源归属地冲突即硬拦截断开。
    /// 轻量出口 IP 复核（单源 Cloudflare Trace，用于切空间复用已验证节点时后台快速核对是否漂移或跨区）。
    static func quickExitIPCheck(proxy: ProxyConfig) async -> (ip: String?, countryCode: String?) {
        guard let configs = try? proxyConfigurations(for: proxy), !configs.isEmpty else { return (nil, nil) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.proxyConfigurations = configs
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 3
        cfg.timeoutIntervalForResource = 4
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let finding = await fetchCloudflareTrace(session: session)
        return (finding?.ip, finding?.countryCode)
    }

    enum ExternalVPNState: String, Sendable, Equatable {
        case notDetected = "未发现外部 VPN"
        case suspected = "疑似存在外部 VPN"
        case unknown = "检测信息不足，无法确认"
    }

    struct SystemNetworkSnapshot: Sendable, Equatable {
        let scopedProxyInterfaces: [String]
        let runningTunnelInterfaces: [String]
        let httpProxyEnabled: Bool
        let httpsProxyEnabled: Bool
        let socksProxyEnabled: Bool
        let pacEnabled: Bool
        let scopedDictAvailable: Bool
        let ifaddrsAvailable: Bool
    }

    struct ExternalVPNReport: Sendable, Equatable {
        let state: ExternalVPNState
        let interfaces: [String]
        let evidence: [String]
        let limitations: [String]
        let checkedAt: Date

        var summary: String {
            switch state {
            case .notDetected:
                return "未发现外部系统 VPN 或全局代理（仅表示公开接口未见明显异常，不代表绝对安全）"
            case .suspected:
                let items = evidence.isEmpty ? interfaces.joined(separator: ", ") : evidence.joined(separator: "；")
                return "疑似存在外部 VPN 或系统代理（\(items)），Kairo 流量可能受外部路由影响"
            case .unknown:
                return "系统网络接口或代理信息不足，无法确认是否存在外部 VPN"
            }
        }
    }

    enum HealthItemStatus: String, Sendable, Equatable {
        case healthy = "正常"
        case warning = "警告"
        case error = "异常"
        case unknown = "未知 / 无法验证"
    }

    struct HealthCheckItemResult: Sendable, Equatable {
        let status: HealthItemStatus
        let detail: String
        let reason: String?
        let checkedAt: Date
    }

    struct LayeredProxyHealthReport: Sendable, Equatable {
        let coreRunning: HealthCheckItemResult
        let localPortReachable: HealthCheckItemResult
        let nodeReachable: HealthCheckItemResult
        let exitUsable: HealthCheckItemResult
        let webKitBound: HealthCheckItemResult
        let networkChanged: HealthCheckItemResult
        let externalVPN: ExternalVPNReport
        let purityReport: IPPurityReport?
        let checkedAt: Date
    }

    nonisolated static func isTunnelInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        // iOS 蜂窝/Wi-Fi 通话（IMS/VoLTE）会常驻创建 ipsec* 接口，不视为外部 VPN；
        // 第三方 VPN 应用在 iOS 上通常使用 utun*（或传统 ppp/tun/tap）。
        return lower.hasPrefix("utun")
            || lower.hasPrefix("ppp")
            || lower.hasPrefix("tap")
            || lower.hasPrefix("tun")
    }

    nonisolated static func isRoutableTunnelAddress(_ addr: UnsafePointer<sockaddr>?) -> Bool {
        guard let addr else { return false }
        let family = Int32(addr.pointee.sa_family)
        if family == AF_INET {
            let sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
            let firstOctet = (ip >> 24) & 0xFF
            let secondOctet = (ip >> 16) & 0xFF
            if firstOctet == 127 || (firstOctet == 169 && secondOctet == 254) || ip == 0 {
                return false
            }
            return true
        }
        if family == AF_INET6 {
            let sin6 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self).pointee
            let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isAllZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            return !isAllZero && !isLoopback && !isLinkLocal
        }
        return false
    }

    nonisolated static func currentSystemNetworkSnapshot() -> SystemNetworkSnapshot {
        let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
        let scopedDictAvailable = (dict != nil)
        let scoped = dict?["__SCOPED__"] as? [String: Any]
        let scopedIfaces = (scoped?.keys.filter { isTunnelInterfaceName($0) } ?? []).sorted()

        func isNonLoopbackProxyEnabled(enableKey: String, hostKey: String) -> Bool {
            guard (dict?[enableKey] as? Int) == 1 else { return false }
            let host = (dict?[hostKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return host != "127.0.0.1" && host != "::1" && host != "localhost"
        }

        let httpProxyEnabled = isNonLoopbackProxyEnabled(enableKey: "HTTPEnable", hostKey: "HTTPProxy")
        let httpsProxyEnabled = isNonLoopbackProxyEnabled(enableKey: "HTTPSEnable", hostKey: "HTTPSProxy")
        let socksProxyEnabled = isNonLoopbackProxyEnabled(enableKey: "SOCKSEnable", hostKey: "SOCKSProxy")
        let pacEnabled = (dict?["ProxyAutoConfigEnable"] as? Int) == 1

        var runningIfaces: Set<String> = []
        var ifaddrsAvailable = false
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            ifaddrsAvailable = true
            defer { freeifaddrs(ifaddrPtr) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = cursor {
                let flags = Int32(ptr.pointee.ifa_flags)
                let upAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
                if upAndRunning, let cName = ptr.pointee.ifa_name {
                    let name = String(cString: cName)
                    if isTunnelInterfaceName(name), isRoutableTunnelAddress(ptr.pointee.ifa_addr) {
                        runningIfaces.insert(name)
                    }
                }
                cursor = ptr.pointee.ifa_next
            }
        }

        return SystemNetworkSnapshot(
            scopedProxyInterfaces: scopedIfaces,
            runningTunnelInterfaces: runningIfaces.sorted(),
            httpProxyEnabled: httpProxyEnabled,
            httpsProxyEnabled: httpsProxyEnabled,
            socksProxyEnabled: socksProxyEnabled,
            pacEnabled: pacEnabled,
            scopedDictAvailable: scopedDictAvailable,
            ifaddrsAvailable: ifaddrsAvailable
        )
    }

    nonisolated static func evaluateExternalVPN(
        snapshot: SystemNetworkSnapshot,
        now: Date = Date()
    ) -> ExternalVPNReport {
        let limitations = [
            "iOS 沙盒限制：Kairo 无法枚举、识别或关闭其他 VPN 应用。",
            "已忽略系统蜂窝/Wi-Fi 通话常用的 ipsec 接口；utun 接口可能来自 iCloud 专用代理、系统服务或网络切换残留，仅作风险提示，不作为绝对判断。",
            "未发现外部 VPN 仅表示当前公开系统接口无明显异常，不代表设备绝对安全。"
        ]

        if !snapshot.scopedDictAvailable && !snapshot.ifaddrsAvailable {
            return ExternalVPNReport(
                state: .unknown,
                interfaces: [],
                evidence: ["无法读取系统代理设置与活跃网络接口"],
                limitations: limitations,
                checkedAt: now
            )
        }

        var evidence: [String] = []
        if !snapshot.runningTunnelInterfaces.isEmpty {
            evidence.append("活跃隧道接口：\(snapshot.runningTunnelInterfaces.joined(separator: ", "))")
        }
        let scopedOnly = snapshot.scopedProxyInterfaces.filter { !snapshot.runningTunnelInterfaces.contains($0) }
        if !scopedOnly.isEmpty {
            evidence.append("系统作用域隧道：\(scopedOnly.joined(separator: ", "))")
        }
        var sysProxies: [String] = []
        if snapshot.httpProxyEnabled { sysProxies.append("HTTP") }
        if snapshot.httpsProxyEnabled { sysProxies.append("HTTPS") }
        if snapshot.socksProxyEnabled { sysProxies.append("SOCKS") }
        if snapshot.pacEnabled { sysProxies.append("PAC") }
        if !sysProxies.isEmpty {
            evidence.append("系统全局代理已开启（\(sysProxies.joined(separator: "/"))）")
        }

        let allInterfaces = Array(Set(snapshot.runningTunnelInterfaces + snapshot.scopedProxyInterfaces)).sorted()
        if !evidence.isEmpty {
            return ExternalVPNReport(
                state: .suspected,
                interfaces: allInterfaces,
                evidence: evidence,
                limitations: limitations,
                checkedAt: now
            )
        }

        if !snapshot.scopedDictAvailable || !snapshot.ifaddrsAvailable {
            return ExternalVPNReport(
                state: .unknown,
                interfaces: [],
                evidence: ["部分系统网络接口信息不可用，无法完全排除外部 VPN"],
                limitations: limitations,
                checkedAt: now
            )
        }

        return ExternalVPNReport(
            state: .notDetected,
            interfaces: [],
            evidence: [],
            limitations: limitations,
            checkedAt: now
        )
    }

    /// 谨慎检测外部系统 VPN / 全局代理冲突（严格区分未发现、疑似存在、信息不足）。
    nonisolated static func detectExternalVPN() -> ExternalVPNReport {
        evaluateExternalVPN(snapshot: currentSystemNetworkSnapshot())
    }

    /// 兼容旧调用的接口列表摘要（仅返回检测到的隧道接口名称）。
    nonisolated static func activeSystemVPNInterfaces() -> [String] {
        detectExternalVPN().interfaces
    }

    static func probeLocalPortReachable(port: Int = CoreManager.spacePort) async -> Bool {
        await SpeedTester.tcpLatency(host: "127.0.0.1", port: port, timeout: 0.4) != nil
    }

    /// 分层检查当前空间的 7 项代理与网络健康状态（互不干扰，绝不影响其他空间）。
    static func diagnoseLayeredHealth(
        for space: Space,
        dataStore: WKWebsiteDataStore,
        coreAlive: Bool,
        coreError: String?,
        networkChanged: Bool
    ) async -> LayeredProxyHealthReport {
        let now = Date()
        let vpnReport = detectExternalVPN()
        let netItem = HealthCheckItemResult(
            status: networkChanged ? .warning : .healthy,
            detail: networkChanged ? "网络环境自上次校验后发生变化" : "网络环境稳定",
            reason: networkChanged ? "建议重新验证节点与出口 IP" : nil,
            checkedAt: now
        )

        let actualConfigs = dataStore.proxyConfigurations
        let boundCount = actualConfigs.count
        let webKitItem: HealthCheckItemResult = {
            if !space.proxyEnabled || space.proxy.kind == .none {
                return HealthCheckItemResult(
                    status: boundCount == 0 ? .warning : .error,
                    detail: boundCount == 0 ? "空间离线，未绑定直连" : "代理已关闭但仍残留绑定",
                    reason: boundCount == 0 ? "代理未启用，保持离线不直连" : "需要清理或重新绑定空间代理",
                    checkedAt: now
                )
            }
            if boundCount == 0 {
                return HealthCheckItemResult(
                    status: .error,
                    detail: "WebKit 数据仓库代理绑定为空",
                    reason: "需要重新绑定独立 WKWebsiteDataStore 代理",
                    checkedAt: now
                )
            }
            let expectedConfigs = try? proxyConfigurations(for: space.proxy)
            switch verifyProxyConfigurations(actual: actualConfigs, expected: expectedConfigs, proxy: space.proxy) {
            case .verified(let detail):
                return HealthCheckItemResult(status: .healthy, detail: detail, reason: nil, checkedAt: now)
            case .unconfirmed(let detail):
                return HealthCheckItemResult(
                    status: .unknown,
                    detail: detail,
                    reason: "Network.ProxyConfiguration 公开 API 无法读取协议类型/主机/端口，标记为未知/无法验证",
                    checkedAt: now
                )
            case .mismatch(let detail):
                return HealthCheckItemResult(
                    status: .error,
                    detail: detail,
                    reason: "请重新绑定独立 WKWebsiteDataStore 代理",
                    checkedAt: now
                )
            }
        }()

        guard space.proxyEnabled, space.proxy.kind != .none else {
            let reason = space.proxy.kind == .none ? "未配置代理节点" : "空间代理开关已关闭"
            let offlineItem = HealthCheckItemResult(status: .warning, detail: reason, reason: "当前空间保持离线（绝不直连）", checkedAt: now)
            return LayeredProxyHealthReport(
                coreRunning: offlineItem,
                localPortReachable: offlineItem,
                nodeReachable: offlineItem,
                exitUsable: offlineItem,
                webKitBound: webKitItem,
                networkChanged: netItem,
                externalVPN: vpnReport,
                purityReport: nil,
                checkedAt: now
            )
        }

        let coreItem: HealthCheckItemResult
        let portItem: HealthCheckItemResult
        if space.proxy.kind == .local {
            coreItem = HealthCheckItemResult(
                status: coreAlive ? .healthy : .error,
                detail: coreAlive ? "本地 Core 运行中" : "本地 Core 未运行或已中断",
                reason: coreAlive ? nil : (coreError ?? "需要重启/恢复本地 Core"),
                checkedAt: now
            )
            let portOK = await probeLocalPortReachable(port: CoreManager.spacePort)
            portItem = HealthCheckItemResult(
                status: portOK ? .healthy : .error,
                detail: portOK ? "127.0.0.1:\(CoreManager.spacePort) 可达" : "127.0.0.1:\(CoreManager.spacePort) 无响应",
                reason: portOK ? nil : "本地代理监听端口不可达",
                checkedAt: now
            )
        } else {
            coreItem = HealthCheckItemResult(
                status: .healthy,
                detail: "直连代理模式（无需本地 Core）",
                reason: nil,
                checkedAt: now
            )
            portItem = HealthCheckItemResult(
                status: .healthy,
                detail: "直连节点（无本地端口）",
                reason: nil,
                checkedAt: now
            )
        }

        let nodeFailure = await healthCheckFailure(proxy: space.proxy, urlString: space.homepageURL)
        let nodeItem = HealthCheckItemResult(
            status: nodeFailure == nil ? .healthy : .error,
            detail: nodeFailure == nil ? "节点可正常访问 \(space.ai.label)" : "节点连通失败",
            reason: nodeFailure,
            checkedAt: now
        )

        let purity = await checkIPPurity(proxy: space.proxy)
        let exitItem: HealthCheckItemResult = {
            if let blocked = purity.blockedReason {
                return HealthCheckItemResult(
                    status: .error,
                    detail: "出口不可用或受限",
                    reason: blocked,
                    checkedAt: now
                )
            }
            if let cc = purity.countryCode, !space.fingerprint.isCoherent(with: cc) {
                return HealthCheckItemResult(
                    status: .error,
                    detail: "出口地区（\(cc)）与指纹时区不一致",
                    reason: "存在跨区风控风险，已阻止加载",
                    checkedAt: now
                )
            }
            if !purity.riskWarnings.isEmpty {
                return HealthCheckItemResult(
                    status: .warning,
                    detail: "\(purity.countryCode ?? "--") · \(purity.exitIP ?? "未知")（\(purity.purityScore)分）",
                    reason: purity.riskWarnings.joined(separator: " / "),
                    checkedAt: now
                )
            }
            return HealthCheckItemResult(
                status: .healthy,
                detail: "\(purity.countryCode ?? "--") · \(purity.exitIP ?? "未知")（\(purity.purityScore)分）",
                reason: nil,
                checkedAt: now
            )
        }()

        return LayeredProxyHealthReport(
            coreRunning: coreItem,
            localPortReachable: portItem,
            nodeReachable: nodeItem,
            exitUsable: exitItem,
            webKitBound: webKitItem,
            networkChanged: netItem,
            externalVPN: vpnReport,
            purityReport: purity,
            checkedAt: now
        )
    }

    /// 跨空间出口 IP 冲突检测：返回其他已锚定同一出口 IP 的空间名称列表。
    static func detectExitIPCollisions(for spaceID: UUID, exitIP: String, among spaces: [Space]) -> [String] {
        let normalized = exitIP.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return [] }
        return spaces.compactMap { other in
            guard other.id != spaceID,
                  let pinned = other.pinnedExitIP?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !pinned.isEmpty,
                  pinned == normalized else { return nil }
            return other.name
        }
    }

    /// 判断代理错误是否为致命错误（鉴权失败/端口拒绝/域名无法解析），遇到时跳过后续多源重试。
    nonisolated static func isFatalProxyError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("407")
            || lower.contains("proxy authentication")
            || lower.contains("econnrefused")
            || lower.contains("connection refused")
            || lower.contains("enotfound")
            || lower.contains("eai_again")
            || lower.contains("no such host")
            || lower.contains("authentication failed")
            || lower.contains("socks") && (lower.contains("auth") || lower.contains("rejected"))
            || lower.contains("invalid proxy")
    }

    /// 将底层代理探测错误映射为简洁可读的中文原因。
    nonisolated static func formatProbeError(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "节点不通或请求超时" }
        let lower = text.lowercased()
        if lower.contains("407") || lower.contains("proxy authentication") || (lower.contains("socks") && lower.contains("auth")) {
            return "代理鉴权失败（407 / 账号密码无效）"
        }
        if lower.contains("econnrefused") || lower.contains("connection refused") {
            return "节点拒绝连接（请检查地址与端口）"
        }
        if lower.contains("enotfound") || lower.contains("eai_again") || lower.contains("no such host") {
            return "无法解析节点域名"
        }
        if lower.contains("timed out") || lower.contains("timeout") || lower.contains("超时") {
            return "连接超时"
        }
        if lower.contains("tls") || lower.contains("ssl") || lower.contains("certificate") || lower.contains("handshake") {
            return "TLS 握手或证书校验失败"
        }
        if lower.contains("reset") || lower.contains("hang up") || lower.contains("broken pipe") {
            return "连接被节点重置"
        }
        return text
    }

    static func checkIPPurity(proxy: ProxyConfig) async -> IPPurityReport {
        guard let configs = try? proxyConfigurations(for: proxy), !configs.isEmpty else {
            return IPPurityReport(
                exitIP: nil, countryCode: nil, city: nil, timeZoneID: nil, asnOrg: nil,
                findings: [], blockedReason: "代理未配置，已保持离线不直连", riskWarnings: []
            )
        }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.proxyConfigurations = configs
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = 10.0
        sessionConfig.timeoutIntervalForResource = 12.0
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }

        var findings: [IPSourceFinding] = await withTaskGroup(of: IPSourceFinding?.self) { group in
            group.addTask { await fetchCloudflareTrace(session: session) }
            group.addTask { await fetchIPWhoIs(session: session) }
            group.addTask { await fetchIPInfo(session: session) }
            group.addTask { await fetchFreeIPAPI(session: session) }
            var collected: [IPSourceFinding] = []
            for await item in group {
                if let item { collected.append(item) }
            }
            return collected
        }

        var valid = findings.filter { $0.ip != nil || $0.countryCode != nil }
        let sawFatal = findings.contains { f in
            f.ip == nil && f.countryCode == nil && isFatalProxyError(f.errorNote ?? "")
        }
        if sawFatal && valid.isEmpty {
            let reason = findings.compactMap(\.errorNote).first.map(formatProbeError) ?? "代理鉴权或连接失败"
            return IPPurityReport(
                exitIP: nil, countryCode: nil, city: nil, timeZoneID: nil, asnOrg: nil,
                findings: findings,
                blockedReason: "\(reason)，已断开不直连",
                riskWarnings: []
            )
        }
        if valid.isEmpty && !sawFatal {
            // 代理刚冷启动时首轮 TLS 握手易抖动，仅在非致命错误时补做 1 次轻量双源重试。
            let retryFindings: [IPSourceFinding] = await withTaskGroup(of: IPSourceFinding?.self) { group in
                group.addTask { await fetchCloudflareTrace(session: session) }
                group.addTask { await fetchIPInfo(session: session) }
                var collected: [IPSourceFinding] = []
                for await item in group {
                    if let item { collected.append(item) }
                }
                return collected
            }
            findings.append(contentsOf: retryFindings)
            valid = findings.filter { $0.ip != nil || $0.countryCode != nil }
        }
        guard !valid.isEmpty else {
            return IPPurityReport(
                exitIP: nil, countryCode: nil, city: nil, timeZoneID: nil, asnOrg: nil,
                findings: findings,
                blockedReason: "多源 IP 检测均不可达或超时，已断开不直连",
                riskWarnings: []
            )
        }

        // 1. 任意来源命中 Tor 节点 -> 立即断开
        if valid.contains(where: { $0.isTor }) {
            let primaryIP = valid.compactMap(\.ip).first
            return IPPurityReport(
                exitIP: primaryIP,
                countryCode: valid.compactMap(\.countryCode).first,
                city: valid.compactMap(\.city).first,
                timeZoneID: valid.compactMap(\.timeZoneID).first,
                asnOrg: valid.compactMap(\.asnOrg).first,
                findings: valid,
                blockedReason: "检测到 Tor 匿名出口，AI 厂商高危拦截，已断开不直连",
                riskWarnings: ["Tor 节点"]
            )
        }

        // 2. 任意来源命中 AI 不支持地区（中国大陆/香港/澳门/俄罗斯等）-> 立即断开
        for f in valid {
            if let cc = f.countryCode, let reason = AIRegionPolicy.blockedReason(for: cc) {
                return IPPurityReport(
                    exitIP: f.ip ?? valid.compactMap(\.ip).first,
                    countryCode: cc,
                    city: f.city ?? valid.compactMap(\.city).first,
                    timeZoneID: f.timeZoneID ?? valid.compactMap(\.timeZoneID).first,
                    asnOrg: f.asnOrg ?? valid.compactMap(\.asnOrg).first,
                    findings: valid,
                    blockedReason: "\(f.sourceName) 检测到\(reason)，已断开不直连",
                    riskWarnings: []
                )
            }
        }

        // 3. 多源归属地一致性检查
        let distinctCountries = Array(Set(valid.compactMap { $0.countryCode?.uppercased() })).sorted()
        if distinctCountries.count > 1 {
            return IPPurityReport(
                exitIP: valid.compactMap(\.ip).first,
                countryCode: distinctCountries.first,
                city: valid.compactMap(\.city).first,
                timeZoneID: valid.compactMap(\.timeZoneID).first,
                asnOrg: valid.compactMap(\.asnOrg).first,
                findings: valid,
                blockedReason: "多源 IP 归属地不一致（\(distinctCountries.joined(separator: " / "))），存在定位漂移风控风险，已断开",
                riskWarnings: ["多源地区冲突"]
            )
        }

        let primaryIP = valid.compactMap(\.ip).first
        let primaryCC = distinctCountries.first
        let primaryCity = valid.compactMap(\.city).first
        let primaryOrg = valid.compactMap(\.asnOrg).first

        var warnings: [String] = []
        if valid.contains(where: { $0.isProxyOrHosting }) || valid.contains(where: { $0.asnType?.lowercased() == "hosting" }) {
            warnings.append("代理/机房标记")
        }
        if let org = primaryOrg?.lowercased() {
            let isKnownResidential = residentialISPKeywords.contains(where: { org.contains($0) })
            if datacenterKeywords.contains(where: { org.contains($0) }) {
                warnings.append("机房/云主机 ASN")
            } else if !isKnownResidential && (commercialKeywords.contains(where: { org.contains($0) }) || valid.contains(where: { $0.asnType?.lowercased() == "business" })) {
                warnings.append("商业/非典型家宽 ASN")
            }
        }
        if valid.count < 4 {
            warnings.append("仅 \(valid.count)/4 源响应")
        }

        return IPPurityReport(
            exitIP: primaryIP,
            countryCode: primaryCC,
            city: primaryCity,
            timeZoneID: valid.compactMap(\.timeZoneID).first,
            asnOrg: primaryOrg,
            findings: valid,
            blockedReason: nil,
            riskWarnings: warnings
        )
    }

    nonisolated private static func fetchCloudflareTrace(session: URLSession) async -> IPSourceFinding? {
        let start = Date()
        guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace") else { return nil }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(from: url)
        } catch {
            let msg = error.localizedDescription
            if isFatalProxyError(msg) {
                return IPSourceFinding(sourceName: "Cloudflare", ip: nil, countryCode: nil,
                                       city: nil, timeZoneID: nil, asnOrg: nil, asnType: nil, latencyMs: nil,
                                       isProxyOrHosting: false, isTor: false, errorNote: msg)
            }
            return nil
        }
        if let http = resp as? HTTPURLResponse, http.statusCode == 407 {
            return IPSourceFinding(sourceName: "Cloudflare", ip: nil, countryCode: nil,
                                   city: nil, timeZoneID: nil, asnOrg: nil, asnType: nil, latencyMs: nil,
                                   isProxyOrHosting: false, isTor: false, errorNote: "407 Proxy Authentication Required")
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        var ip: String?
        var loc: String?
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("ip=") {
                ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.hasPrefix("loc=") {
                loc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
        }
        return IPSourceFinding(sourceName: "Cloudflare", ip: ip, countryCode: loc,
                               city: nil, timeZoneID: nil, asnOrg: nil, asnType: nil, latencyMs: ms,
                               isProxyOrHosting: false, isTor: false)
    }

    nonisolated private static func fetchIPWhoIs(session: URLSession) async -> IPSourceFinding? {
        let start = Date()
        guard let url = URL(string: "https://ipwho.is/"),
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["success"] as? Bool) != false else { return nil }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let ip = json["ip"] as? String
        let cc = (json["country_code"] as? String)?.uppercased()
        let city = json["city"] as? String
        let conn = json["connection"] as? [String: Any]
        let org = (conn?["org"] as? String) ?? (conn?["isp"] as? String)
        let connType = conn?["type"] as? String
        let tzObj = json["timezone"] as? [String: Any]
            let tzID = tzObj?["id"] as? String
            let sec = json["security"] as? [String: Any]
        let isTor = (sec?["tor"] as? Bool) == true
        let isProxy = (sec?["proxy"] as? Bool) == true
            || (sec?["vpn"] as? Bool) == true
            || (sec?["hosting"] as? Bool) == true
        return IPSourceFinding(sourceName: "ipwho.is", ip: ip, countryCode: cc,
                               city: city, timeZoneID: (json["timezone"] as? [String: Any])?["id"] as? String, asnOrg: org, asnType: connType, latencyMs: ms,
                               isProxyOrHosting: isProxy, isTor: isTor)
    }

    nonisolated private static func fetchIPInfo(session: URLSession) async -> IPSourceFinding? {
        let start = Date()
        guard let url = URL(string: "https://ipinfo.io/json"),
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let ip = json["ip"] as? String
        let cc = (json["country"] as? String)?.uppercased()
        let city = json["city"] as? String
        let org = json["org"] as? String
        return IPSourceFinding(sourceName: "ipinfo.io", ip: ip, countryCode: cc,
                               city: city, timeZoneID: json["timezone"] as? String, asnOrg: org, asnType: nil, latencyMs: ms,
                               isProxyOrHosting: false, isTor: false)
    }

    nonisolated private static func fetchFreeIPAPI(session: URLSession) async -> IPSourceFinding? {
        let start = Date()
        guard let url = URL(string: "https://freeipapi.com/api/json"),
              let (data, resp) = try? await session.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let ip = json["ipAddress"] as? String
        let cc = (json["countryCode"] as? String)?.uppercased()
        let city = json["cityName"] as? String
        let isProxy = (json["isProxy"] as? Bool) == true
        return IPSourceFinding(sourceName: "FreeIPAPI", ip: ip, countryCode: cc,
                               city: city, timeZoneID: nil, asnOrg: nil, asnType: nil, latencyMs: ms,
                               isProxyOrHosting: isProxy, isTor: false)
    }


    static func describeURLError(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return error.localizedDescription }
        switch urlError.code {
        case .timedOut: return "请求超时（10 秒没回）"
        case .cannotFindHost: return "找不到节点服务器"
        case .cannotConnectToHost: return "连不上节点服务器"
        case .networkConnectionLost: return "连接中途断了"
        case .notConnectedToInternet: return "手机没网"
        case .cancelled: return "请求被取消了"
        default: return urlError.localizedDescription
        }
    }


    // MARK: - Subscription import

    /// Fetch a subscription over HTTPS only. The URL carries a token and
    /// is a secret: it is never logged and never leaves the device except
    /// in this one HTTPS fetch. On failure the cached nodes stay in use.
    static func importSubscription(url: URL, name: String) async throws -> Subscription {
        guard url.scheme?.lowercased() == "https",
              let originalHost = url.host?.lowercased(),
              !originalHost.isEmpty,
              url.user == nil, url.password == nil else {
            throw ProxyError.insecureSubscriptionURL
        }

        // 订阅 URL 本身就是访问凭证。使用无 Cookie、无缓存的临时会话，
        // 由 URLSessionDownloadDelegate 在下载过程中限制实际写入字节数。
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 35
        configuration.httpAdditionalHeaders = [
            "Accept": "text/plain, application/json, application/yaml, text/yaml, */*",
            "User-Agent": "Kairo/\(AppVersion.current)"
        ]
        let redirectGuard = SubscriptionRedirectGuard(
            allowedHost: originalHost,
            allowedPort: url.port,
            maximumBytes: Int64(maximumSubscriptionBytes)
        )
        let session = URLSession(configuration: configuration,
                                 delegate: redirectGuard,
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let temporaryFile: URL
        let response: URLResponse
        do {
            (temporaryFile, response) = try await session.download(for: request)
        } catch {
            if redirectGuard.didRejectOversize {
                throw ProxyError.subscriptionTooLarge
            }
            if redirectGuard.didRejectRedirect {
                throw ProxyError.subscriptionRedirectedInsecurely
            }
            throw ProxyError.subscriptionFetchFailed
        }
        defer { try? FileManager.default.removeItem(at: temporaryFile) }

        let originalPort = url.port ?? 443
        guard !redirectGuard.didRejectRedirect,
              !redirectGuard.didRejectOversize,
              let finalURL = response.url,
              finalURL.scheme?.lowercased() == "https",
              finalURL.host?.lowercased() == originalHost,
              (finalURL.port ?? 443) == originalPort else {
            if redirectGuard.didRejectOversize { throw ProxyError.subscriptionTooLarge }
            throw ProxyError.subscriptionRedirectedInsecurely
        }
        guard let http = response as? HTTPURLResponse else {
            throw ProxyError.subscriptionFetchFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw ProxyError.subscriptionHTTPStatus(http.statusCode)
        }
        if response.expectedContentLength > Int64(maximumSubscriptionBytes) {
            throw ProxyError.subscriptionTooLarge
        }

        // 下载委托在数据写入过程中执行硬限制；完成后再检查文件大小，
        // 防御 Content-Length 不准确或委托回调时序差异。
        let attributes = try FileManager.default.attributesOfItem(atPath: temporaryFile.path)
        let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
        try validateSubscriptionPayloadSize(fileSize)
        let data = try Data(contentsOf: temporaryFile, options: .mappedIfSafe)
        let result = try parseSubscription(data, url: finalURL)
        return Subscription(id: UUID(), name: name, url: url, nodes: result.nodes,
                            lastUpdated: Date(), skipped: result.skipped)
    }

    /// Parse Clash YAML / sing-box JSON / base64 node lists.
    /// vmess / vless / trojan / ss / anytls 走 v0.3 内核（needsCore = true），
    /// http / socks5 直接连。认出来但用不上的节点（协议暂不支持、
    /// 缺字段）不丢掉，放进 result.skipped，界面上显示原因——
    /// 2026-12-03 的订阅 49 个节点只导进来 14 个，就是悄悄丢掉的教训。
    static func parseSubscription(_ data: Data, url: URL) throws -> SubscriptionParser.ParseResult {
        do {
            let result = try SubscriptionParser.parse(data)
            // 全部节点暂不支持时也保留订阅和 skipped 原因，不能把
            // “识别到了但当前内核不能运行”伪装成“订阅内容为空”。
            guard !result.nodes.isEmpty || !result.skipped.isEmpty else {
                throw ProxyError.subscriptionParseFailed
            }
            return result
        } catch is ProxyError {
            throw ProxyError.subscriptionParseFailed
        } catch {
            throw ProxyError.subscriptionParseFailed
        }
    }
}

/// One node from a subscription.
/// - `kind` is the WKWebsiteDataStore kind: `.http` / `.socks5` go
///   straight to the node (v0.2, no core); protocol nodes (vmess /
///   vless / trojan / ss) are `.local` + `needsCore = true` — the
///   data store points at the per-Space local listener the v0.3 core
///   will serve. They are never silently downgraded to direct.
/// - `proto` is the subscription protocol ("http", "socks5", "vmess",
///   "vless", "trojan", "ss"); `uuid` / `password` carry the node
///   credentials. v0.1 stores them in subscriptions.json (same
///   posture as spaces.json); v0.2 moves them to the Keychain and
///   leaves only `credentialRef` here.
struct ProxyNode: Identifiable, Codable, Equatable {
    var id: UUID
    var label: String
    var kind: ProxyConfig.Kind
    var proto: String = ""
    var host: String
    var port: Int
    var username: String? = nil
    var password: String? = nil
    var uuid: String? = nil
    var tls: Bool = false
    var country: String?
    var credentialRef: String?
    var needsCore: Bool
    var latencyMs: Int?
    // v0.3：内核出站要用的传输细节。旧订阅数据里没有这些字段，
    // 解码时按默认值走（tcp、无 TLS SNI、无 flow），重新导入订阅会补全。
    var network: String = "tcp"    // tcp / ws / grpc
    var wsPath: String? = nil      // ws 路径 / grpc 服务名
    var wsHost: String? = nil      // ws Host 头
    var sni: String? = nil         // TLS SNI，默认用节点域名
    var alpn: [String]? = nil      // TLS ALPN
    var flow: String? = nil        // vless xtls-rprx-vision
    var cipher: String? = nil      // vmess security / ss 加密方式
    var alterId: Int = 0           // vmess alterId，默认 0
    // 订阅里写的 skip-cert-verify / insecure：节点要求跳过证书校验
    // （服务器证书和 SNI 对不上，或自签）。不按它写，TLS 握手就失败。
    // 这是订阅自己的要求，不是我们放宽——小火箭也是这么做的。
    var skipCertVerify: Bool = false
    /// v0.7.2：默认严格校验证书；仅当订阅要求 skipCertVerify 且用户显式确认后才允许关闭代理 TLS 证书校验。
    var allowInsecureConfirmed: Bool = false
    /// v0.8.4：异常节点隔离标记；隔离后不可被手动或自动选中，可随时解除。
    var quarantined: Bool = false
    // VLESS Reality（2026-12-03 加的，修“所有 VLESS 全超时”）：
    // 很多 VLESS 节点用 Reality——握手看起来和正常网站一模一样，
    // 服务器拿公钥验客户端。没有这三个字段，内核就按普通 TLS
    // 去握手，Reality 服务器直接拒绝，测速和浏览器都超时。
    // vless:// 链接里是 pbk / sid / fp，Clash 里是 reality-opts
    // （public-key / short-id）+ client-fingerprint，
    // sing-box JSON 里是 tls.reality / tls.utls。
    // 没有公钥就不算 Reality（普通 TLS 节点不受影响）。
    var realityPublicKey: String? = nil   // pbk / public-key
    var realityShortID: String? = nil     // sid / short-id（hex，最长 16 字符）
    var utlsFingerprint: String? = nil    // fp / client-fingerprint（chrome 等）
    /// 是不是 Reality 节点：有公钥就算。Reality 必须配 uTLS 指纹
    /// （sing-box 的 reality_client 强制要求 utls，没它直接报错），
    /// 没写 fp 就默认 chrome（sing-box 空指纹也默认 chrome）。
    var isReality: Bool {
        guard let k = realityPublicKey, !k.isEmpty else { return false }
        return true
    }

    /// 节点配置等价签名（覆盖 sing-box 全部连接参数并归一化默认值，忽略随机 id 与测速 latencyMs）。
    var endpointSignature: String {
        let normNet = network.isEmpty ? "tcp" : network.lowercased()
        let normPath = (normNet == "ws" || normNet == "http" || normNet == "h2" || normNet == "httpupgrade")
            ? (wsPath ?? "/")
            : (wsPath ?? "")
        let normSNI = (sni?.isEmpty == false ? sni! : host).lowercased()
        let normFP = (realityPublicKey?.isEmpty == false) ? (utlsFingerprint?.isEmpty == false ? utlsFingerprint! : "chrome") : (utlsFingerprint ?? "")
        return [
            proto.lowercased(),
            kind.rawValue,
            host.lowercased(),
            String(port),
            username ?? "",
            password ?? "",
            uuid ?? "",
            tls ? "1" : "0",
            normNet,
            normPath,
            wsHost ?? "",
            normSNI,
            (alpn ?? []).joined(separator: ","),
            flow ?? "",
            cipher ?? "",
            String(alterId),
            skipCertVerify ? "1" : "0",
            allowInsecureConfirmed ? "1" : "0",
            realityPublicKey ?? "",
            realityShortID ?? "",
            normFP,
        ].joined(separator: "|")
    }

    init(
        id: UUID,
        label: String,
        kind: ProxyConfig.Kind,
        proto: String = "",
        host: String,
        port: Int,
        username: String? = nil,
        password: String? = nil,
        uuid: String? = nil,
        tls: Bool = false,
        country: String? = nil,
        credentialRef: String? = nil,
        needsCore: Bool,
        latencyMs: Int? = nil,
        network: String = "tcp",
        wsPath: String? = nil,
        wsHost: String? = nil,
        sni: String? = nil,
        alpn: [String]? = nil,
        flow: String? = nil,
        cipher: String? = nil,
        alterId: Int = 0,
        skipCertVerify: Bool = false,
        allowInsecureConfirmed: Bool = false,
        quarantined: Bool = false,
        realityPublicKey: String? = nil,
        realityShortID: String? = nil,
        utlsFingerprint: String? = nil
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.proto = proto
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.uuid = uuid
        self.tls = tls
        self.country = country
        self.credentialRef = credentialRef
        self.needsCore = needsCore
        self.latencyMs = latencyMs
        self.network = network
        self.wsPath = wsPath
        self.wsHost = wsHost
        self.sni = sni
        self.alpn = alpn
        self.flow = flow
        self.cipher = cipher
        self.alterId = alterId
        self.skipCertVerify = skipCertVerify
        self.allowInsecureConfirmed = allowInsecureConfirmed
        self.quarantined = quarantined
        self.realityPublicKey = realityPublicKey
        self.realityShortID = realityShortID
        self.utlsFingerprint = utlsFingerprint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        kind = try c.decode(ProxyConfig.Kind.self, forKey: .kind)
        proto = try c.decodeIfPresent(String.self, forKey: .proto) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decodeIfPresent(String.self, forKey: .username)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        uuid = try c.decodeIfPresent(String.self, forKey: .uuid)
        tls = try c.decodeIfPresent(Bool.self, forKey: .tls) ?? false
        country = try c.decodeIfPresent(String.self, forKey: .country)
        credentialRef = try c.decodeIfPresent(String.self, forKey: .credentialRef)
        needsCore = try c.decode(Bool.self, forKey: .needsCore)
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? "tcp"
        wsPath = try c.decodeIfPresent(String.self, forKey: .wsPath)
        wsHost = try c.decodeIfPresent(String.self, forKey: .wsHost)
        sni = try c.decodeIfPresent(String.self, forKey: .sni)
        alpn = try c.decodeIfPresent([String].self, forKey: .alpn)
        flow = try c.decodeIfPresent(String.self, forKey: .flow)
        cipher = try c.decodeIfPresent(String.self, forKey: .cipher)
        alterId = try c.decodeIfPresent(Int.self, forKey: .alterId) ?? 0
        skipCertVerify = try c.decodeIfPresent(Bool.self, forKey: .skipCertVerify) ?? false
        allowInsecureConfirmed = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureConfirmed) ?? false
        quarantined = try c.decodeIfPresent(Bool.self, forKey: .quarantined) ?? false
        realityPublicKey = try c.decodeIfPresent(String.self, forKey: .realityPublicKey)
        realityShortID = try c.decodeIfPresent(String.self, forKey: .realityShortID)
        utlsFingerprint = try c.decodeIfPresent(String.self, forKey: .utlsFingerprint)
    }
}

/// One imported subscription. The URL is a secret.
/// 导入时认出来但用不上的节点（比如协议暂不支持），存在这里，
/// 界面上要显示出来——不能悄悄丢掉，用户会以为订阅只有这几个节点。
struct Subscription: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var url: URL
    var nodes: [ProxyNode]
    var lastUpdated: Date
    var autoUpdateHours: Int = 12
    var skipped: [SkippedNode] = []
}

/// 导入时跳过的节点：名字 + 为什么跳过，界面上直接显示。
struct SkippedNode: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var label: String
    var reason: String
}
