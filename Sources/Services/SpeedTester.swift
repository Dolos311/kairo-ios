import Foundation
import Network

/// 节点测速：先并行 TCP 探活，再通过内核 urltest 验证可用性。
enum SpeedTester {
    /// 通过代理发起轻量 HTTPS 连通探针，返回毫秒数；超时或不通返回 nil。
    static func httpLatency(proxyConfigs: [ProxyConfiguration], targetURL: String = "https://detectportal.firefox.com/success.txt", timeout: TimeInterval = 6) async -> Int? {
        guard !proxyConfigs.isEmpty, let url = URL(string: targetURL) else { return nil }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.proxyConfigurations = proxyConfigs
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout + 1.5
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let start = Date()
        do {
            let (_, response) = try await session.data(from: url)
            guard let code = (response as? HTTPURLResponse)?.statusCode, (200...499).contains(code), code != 407 else {
                return nil
            }
            return Int(Date().timeIntervalSince(start) * 1000)
        } catch {
            return nil
        }
    }

    /// TCP 直连节点服务器 host:port，返回毫秒数；超时或不通返回 nil。
    static func tcpLatency(host: String, port: Int, timeout: TimeInterval = 5) async -> Int? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return nil }
        return await withCheckedContinuation { cont in
            TCPProbe().start(host: host, port: nwPort, timeout: timeout, continuation: cont)
        }
    }
}

/// 一次 TCP 探测：ready、失败、超时三条路都可能到，
/// 但 continuation 只恢复一次（锁 + finished 标志保证）。
/// Swift 6 要求 @Sendable 闭包里抓的东西是 Sendable 的，
/// 所以状态不放在局部闭包里，放进这个类里（@unchecked Sendable，
/// 内部用 NSLock 保护）；连接的状态回调强引用它，探测结束
/// 取消连接后引用环就断了。
private final class TCPProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Int?, Never>?
    private var connection: NWConnection?

    func start(host: String, port: NWEndpoint.Port, timeout: TimeInterval,
               continuation: CheckedContinuation<Int?, Never>) {
        self.continuation = continuation
        let start = Date()
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        self.connection = conn
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                self.finish(Int(Date().timeIntervalSince(start) * 1000))
            case .failed, .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        conn.start(queue: .global())
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.finish(nil)
        }
    }

    private func finish(_ ms: Int?) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, let cont = continuation else { return }
        finished = true
        connection?.cancel()
        continuation = nil
        cont.resume(returning: ms)
    }
}

/// 测速结果存在 App 这一层：菜单、订阅列表、节点列表到处都显示同一份。
/// 失败要写得出原因（内核起不来 / 节点不通 / 超时），不能只写“失败”——
/// 2026-12-03 那次全部超时，原因就是界面上什么都没写，只能靠猜。
@MainActor
final class SpeedTestStore: ObservableObject {
    enum Result {
        case testing
        case ms(Int)
        case failed(String)
    }

    @Published private(set) var results: [UUID: Result] = [:]

    func result(for nodeID: UUID) -> Result? { results[nodeID] }

    func isUnavailable(_ node: ProxyNode) -> Bool {
        if node.quarantined { return true }
        guard AIRegionPolicy.isSupported(countryCode: node.country) else { return true }
        if case .failed = results[node.id] { return true }
        return false
    }

    func test(node: ProxyNode, targetURL: String? = nil) async {
        if node.quarantined {
            results[node.id] = .failed("节点已隔离")
            return
        }
        results[node.id] = .testing
        if node.needsCore {
            let (ms, error) = await CoreManager.shared.testNode(node, targetURL: targetURL)
            if let ms {
                results[node.id] = .ms(ms)
            } else {
                results[node.id] = .failed(ProxyManager.formatProbeError(error ?? "节点不通"))
            }
        } else {
            let ms = await SpeedTester.tcpLatency(host: node.host, port: node.port, timeout: 3.5)
            results[node.id] = ms.map { .ms($0) } ?? .failed("节点不通或请求超时")
        }
    }

    /// 加速批量测速：并行 TCP 预筛（2.8s）淘汰死节点，存活节点按 TCP 延迟从快到慢串行走内核探测。
    func testAll(nodes: [ProxyNode], targetURL: String? = nil) async {
        let activeNodes = nodes.filter { !$0.quarantined }
        for node in activeNodes {
            results[node.id] = .testing
        }
        let direct = activeNodes.filter { !$0.needsCore }
        let core = activeNodes.filter { $0.needsCore }
        let survivors: [(node: ProxyNode, tcpMs: Int)] = await withTaskGroup(of: (ProxyNode, Int)?.self) { group in
            for node in direct {
                group.addTask {
                    await self.test(node: node, targetURL: targetURL)
                    return nil
                }
            }
            for node in core {
                group.addTask {
                    if let tcpMs = await SpeedTester.tcpLatency(host: node.host, port: node.port, timeout: 2.8) {
                        return (node, tcpMs)
                    }
                    await MainActor.run { self.results[node.id] = .failed("连不上节点服务器") }
                    return nil
                }
            }
            var out: [(ProxyNode, Int)] = []
            for await item in group {
                if let item { out.append(item) }
            }
            return out
        }
        for item in survivors.sorted(by: { $0.tcpMs < $1.tcpMs }) {
            await test(node: item.node, targetURL: targetURL)
        }
        let okCount = nodes.filter { if case .ms = results[$0.id] { return true }; return false }.count
        let failCount = nodes.filter { if case .failed = results[$0.id] { return true }; return false }.count
        RuntimeAuditLog.shared.record(
            module: "SpeedTest",
            status: okCount > 0 ? .ok : .warn,
            detail: "total=\(nodes.count) ok=\(okCount) failed=\(failCount) targetAI=\(targetURL != nil)"
        )
    }

    /// 真实测量当前活动空间正在使用的代理延迟（经实际代理配置发起轻量 HTTPS 探针，绝不造假）。
    func measureActiveProxyLatency(for space: Space, node: ProxyNode?) async {
        let key = node?.id ?? space.id
        guard space.proxyEnabled, space.proxy.kind != .none,
              let configs = try? ProxyManager.proxyConfigurations(for: space.proxy),
              !configs.isEmpty else {
            results.removeValue(forKey: key)
            return
        }
        results[key] = .testing
        if let ms = await SpeedTester.httpLatency(proxyConfigs: configs, timeout: 6) {
            results[key] = .ms(ms)
        } else {
            results[key] = .failed("代理未响应")
        }
    }
}

