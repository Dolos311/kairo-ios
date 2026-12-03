import XCTest
import WebKit
@testable import Kairo

@MainActor
final class KairoTests: XCTestCase {
    func testSpaceEncodingAndBackwardCompatibility() throws {
        let fp = FingerprintProfile.defaultEnglish()
        let space = Space(
            name: "Space A",
            colorHex: "#5B8DEF",
            emoji: "🚀",
            fingerprint: fp,
            proxy: ProxyConfig(
                kind: .local, host: nil, port: nil, username: nil, password: nil,
                localPort: 18002, nodeLabel: "US-1", country: "US", subscriptionID: UUID().uuidString
            ),
            ai: .chatgpt,
            homepageURL: "https://chatgpt.com/"
        )
        let data = try JSONEncoder().encode([space])
        let decoded = try JSONDecoder().decode([Space].self, from: data)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].fingerprint, fp)
        XCTAssertEqual(decoded[0].ai, .chatgpt)
        XCTAssertNil(decoded[0].tags)
    }

    func testProxyNodeEndpointSignatureCoversSingBoxParametersAndDefaults() {
        let a = ProxyNode(
            id: UUID(), label: "US-01", kind: .local, proto: "vless",
            host: "example.com", port: 443, uuid: "11111111-1111-1111-1111-111111111111",
            tls: true, country: "US", needsCore: true, latencyMs: 120,
            network: "ws", wsPath: nil, sni: nil, realityPublicKey: "pk1", utlsFingerprint: nil
        )
        var b = a
        b.id = UUID()
        b.latencyMs = 280
        // 默认值归一化等价：wsPath nil == "/", sni nil == host, reality fp nil == "chrome"
        b.wsPath = "/"
        b.sni = "EXAMPLE.COM"
        b.utlsFingerprint = "chrome"
        XCTAssertEqual(a.endpointSignature, b.endpointSignature)

        var c = a
        c.port = 8443
        XCTAssertNotEqual(a.endpointSignature, c.endpointSignature)

        var d = a
        d.realityShortID = "abcd1234"
        XCTAssertNotEqual(a.endpointSignature, d.endpointSignature)
    }

    func testCoreManagerVerificationCacheTTLAndInvalidation() {
        let node = ProxyNode(
            id: UUID(), label: "US-Cache", kind: .local, proto: "trojan",
            host: "cache.example.com", port: 443, password: "secret",
            tls: true, country: "US", needsCore: true
        )
        CoreManager.shared.invalidateAllNodeVerifications()
        XCTAssertFalse(CoreManager.shared.isNodeVerifiedInSession(node, expectedExitIP: "1.2.3.4"))

        CoreManager.shared.markNodeVerified(node, exitIP: "1.2.3.4", countryCode: "US")
        XCTAssertTrue(CoreManager.shared.isNodeVerifiedInSession(node, expectedExitIP: "1.2.3.4"))
        // 出口 IP 漂移时缓存必须失效
        XCTAssertFalse(CoreManager.shared.isNodeVerifiedInSession(node, expectedExitIP: "5.6.7.8"))

        // 订阅刷新产生新 UUID 时仍命中同一节点验证缓存
        var refreshed = node
        refreshed.id = UUID()
        XCTAssertTrue(CoreManager.shared.isNodeVerifiedInSession(refreshed, expectedExitIP: "1.2.3.4"))

        CoreManager.shared.invalidateNodeVerification(for: node)
        XCTAssertFalse(CoreManager.shared.isNodeVerifiedInSession(node, expectedExitIP: "1.2.3.4"))
    }

    func testSingBoxConfigValidJSONAndDualProxyDNS() throws {
        let node = ProxyNode(
            id: UUID(), label: "US-Trojan", kind: .local, proto: "trojan",
            host: "node.example.com", port: 443, password: "secret",
            tls: true, country: "US", needsCore: true
        )
        let spaceJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort, forSpeedTest: false)
        let obj = try XCTSerializationHelper.jsonDict(spaceJSON)
        let inbounds = obj["inbounds"] as? [[String: Any]]
        XCTAssertEqual(inbounds?.first?["listen_port"] as? Int, CoreManager.spacePort)

        let dns = obj["dns"] as? [String: Any]
        let servers = dns?["servers"] as? [[String: Any]] ?? []
        let tags = servers.compactMap { $0["tag"] as? String }
        XCTAssertTrue(tags.contains("proxy-dns"))
        XCTAssertTrue(tags.contains("proxy-dns-bak"))
        XCTAssertEqual(dns?["final"] as? String, "proxy-dns")

        let testJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.testPort, forSpeedTest: true)
        let testObj = try XCTSerializationHelper.jsonDict(testJSON)
        let exp = testObj["experimental"] as? [String: Any]
        let cache = exp?["cache_file"] as? [String: Any]
        XCTAssertEqual(cache?["path"] as? String, "cache-test.db")
    }

    func testContentBlockerProtectsAIAndAuthDomains() throws {
        XCTAssertFalse(ContentBlocker.hasAuthConflict())
        let json = ContentBlocker.buildSafeRulesJSON()
        let data = try XCTUnwrap(json.data(using: .utf8))
        let arr = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertFalse(arr.isEmpty)
        for protected in ["muse.ai", "chatgpt.com", "claude.ai", "grok.com", "metaaivm.com", "facebook.com", "cloudflare.com"] {
            XCTAssertFalse(json.contains(protected), "Should never block protected domain \(protected)")
        }
    }

    func testFingerprintAuditCoherenceAndComparison() {
        let fp = FingerprintProfile.defaultEnglish()
        XCTAssertTrue(fp.isCoherent(with: "US"))
        XCTAssertFalse(fp.isCoherent(with: "JP"))
        XCTAssertFalse(fp.isCoherent(with: "CN"))

        let matchingJSON = """
        {
          "userAgent": "\(fp.userAgent)",
          "platform": "\(fp.platform)",
          "language": "\(fp.language)",
          "timeZone": "\(fp.timeZoneID)",
          "screenWidth": \(fp.screenWidth),
          "screenHeight": \(fp.screenHeight),
          "colorDepth": \(fp.colorDepth),
          "hardwareConcurrency": \(fp.hardwareConcurrency),
          "maxTouchPoints": \(fp.maxTouchPoints),
          "webGLVendor": "\(fp.webGLVendor)",
          "webGLRenderer": "\(fp.webGLRenderer)",
          "protoThrows": true,
          "dtfOk": true,
          "webtransport": "undefined",
          "battery": "undefined"
        }
        """
        XCTAssertTrue(FingerprintAudit.compare(jsonString: matchingJSON, expected: fp).isEmpty)
    }

    func testSpaceBackupRoundTripExcludesSecrets() throws {
        var space = Space(name: "Work AI", emoji: "🧠")
        space.tags = ["work", "us"]
        space.note = "Primary account"
        let data = try SpaceBackupService.exportJSON(spaces: [space], appVersion: "0.7.1")
        let restored = try SpaceBackupService.decodeSpaces(from: data)
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored[0].name, "Work AI")
        XCTAssertEqual(restored[0].tags, ["work", "us"])
        XCTAssertEqual(restored[0].proxy.kind, .none)
        XCTAssertEqual(restored[0].fingerprint, space.fingerprint)
    }

    // MARK: - P1 真实空间切换集成测试

    func testRealSpaceStoreSwitchToUpdatesActiveSpaceAndLastUsedAt() {
        let store = SpaceStore()
        let initialCount = store.spaces.count
        store.createSpace(
            name: "Switch-A", emoji: "🅰️",
            fingerprint: .defaultEnglish(), proxy: .none, ai: .muse
        )
        store.createSpace(
            name: "Switch-B", emoji: "🅱️",
            fingerprint: .defaultEnglish(), proxy: .none, ai: .chatgpt
        )
        XCTAssertEqual(store.spaces.count, initialCount + 2)
        let spaceA = store.spaces[store.spaces.count - 2]
        let spaceB = store.spaces[store.spaces.count - 1]
        defer {
            store.deleteSpace(spaceA)
            store.deleteSpace(spaceB)
        }

        XCTAssertEqual(store.activeSpaceID, spaceB.id)
        store.switchTo(spaceA)
        XCTAssertEqual(store.activeSpaceID, spaceA.id)
        XCTAssertNotNil(store.spaces.first(where: { $0.id == spaceA.id })?.lastUsedAt)

        store.switchTo(spaceB)
        XCTAssertEqual(store.activeSpaceID, spaceB.id)
    }

    func testWKWebsiteDataStoreCookieIsolationAndWebViewRecreationPersistence() async throws {
        let idA = UUID()
        let idB = UUID()
        let storeA = WKWebsiteDataStore(forIdentifier: idA)
        let storeB = WKWebsiteDataStore(forIdentifier: idB)
        defer {
            storeA.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
            storeB.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }

        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "example.com",
            .path: "/",
            .name: "kairo_session",
            .value: "space_a_only_token",
            .secure: "TRUE",
        ]))
        await storeA.httpCookieStore.setCookie(cookie)

        let cookiesA = await storeA.httpCookieStore.allCookies()
        let cookiesB = await storeB.httpCookieStore.allCookies()
        XCTAssertTrue(cookiesA.contains(where: { $0.name == "kairo_session" && $0.value == "space_a_only_token" }))
        XCTAssertFalse(cookiesB.contains(where: { $0.name == "kairo_session" }))

        // 模拟 WebView 销毁重建后，原空间 DataStore 登录 Cookie 仍然完整保留
        var spaceA = Space(name: "PersistA", emoji: "🔐")
        spaceA.dataStoreID = idA
        var wv1: WKWebView? = WebViewFactory.makeWebView(for: spaceA)
        XCTAssertTrue(WebViewFactory.verifyBinding(wv1!, expected: idA))
        wv1?.stopLoading()
        wv1 = nil

        let wv2 = WebViewFactory.makeWebView(for: spaceA)
        XCTAssertTrue(WebViewFactory.verifyBinding(wv2, expected: idA))
        let cookiesAfterRecreate = await wv2.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(cookiesAfterRecreate.contains(where: { $0.name == "kairo_session" && $0.value == "space_a_only_token" }))
    }

    func testBrowserStateSwitchGenerationGuardsStaleAsyncTasks() {
        let state = BrowserState()
        let g0 = state.switchGeneration
        state.readyStages = SpaceReadyStages(coreReady: true, localProxyReady: true, exitVerified: true, pageReady: true, chatTransportReady: true)

        state.prepareForSpaceSwitch(homepageURL: "https://chatgpt.com/")
        let g1 = state.switchGeneration
        XCTAssertGreaterThan(g1, g0)
        XCTAssertFalse(state.readyStages.canMountWebView)
        XCTAssertFalse(state.readyStages.pageReady)
        XCTAssertFalse(state.readyStages.chatTransportReady)

        state.prepareForSpaceSwitch(homepageURL: "https://claude.ai/")
        let g2 = state.switchGeneration
        XCTAssertGreaterThan(g2, g1)
        // 旧异步任务持有的 g1 != 当前 g2，不得覆盖新空间状态
        XCTAssertNotEqual(g1, state.switchGeneration)
    }

    func testProxyTransactionRollbackDoesNotCommitFailedNode() async {
        let store = SpaceStore()
        store.createSpace(
            name: "Rollback-Test", emoji: "🛡️",
            fingerprint: .defaultEnglish(), proxy: .none, ai: .muse
        )
        let target = store.spaces.last!
        defer { store.deleteSpace(target) }

        let badNode = ProxyNode(
            id: UUID(), label: "Bad-HTTP", kind: .http, proto: "http",
            host: "127.0.0.1", port: 59999, tls: false, country: "US", needsCore: false
        )
        do {
            try await store.applyProxy(node: badNode, subscriptionID: UUID(), to: target)
            XCTFail("Expected applyProxy to fail on unreachable local port")
        } catch {
            let current = store.spaces.first(where: { $0.id == target.id })
            XCTAssertEqual(current?.proxyEnabled, false)
            XCTAssertEqual(current?.proxy.kind, .none)
            let ds = WKWebsiteDataStore(forIdentifier: target.dataStoreID)
            XCTAssertTrue(ds.proxyConfigurations.isEmpty)
        }
    }

    func testSwitchDiagnosticsSeparatesHeadersFromSSEStreamDuration() {
        SwitchDiagnostics.shared.clear()
        let spaceA = Space(name: "A", emoji: "1️⃣")
        let spaceB = Space(name: "B", emoji: "2️⃣")
        _ = SwitchDiagnostics.shared.beginSwitch(from: spaceA, to: spaceB)
        SwitchDiagnostics.shared.markFirstRequest(spaceID: spaceB.id, sanitizedURL: "https://chatgpt.com/backend-api/conversation?token=SECRET")
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "fetch_headers", durationMs: 140, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "sse_first_chunk", durationMs: 420, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "sse_end", durationMs: 3650, statusCode: 200, ok: true)

        let rec = SwitchDiagnostics.shared.switches.last
        XCTAssertEqual(rec?.firstChatHeadersDurationMs, 140)
        XCTAssertEqual(rec?.firstSSEFirstChunkMs, 420)
        XCTAssertEqual(rec?.firstSSETotalDurationMs, 3650)

        let report = SwitchDiagnostics.shared.exportSanitizedReport()
        XCTAssertFalse(report.contains("SECRET"))
        XCTAssertTrue(report.contains("headersMs=140"))
        XCTAssertTrue(report.contains("sseTotalMs=3650"))
    }
}

private enum XCTSerializationHelper {
    static func jsonDict(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
