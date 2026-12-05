import XCTest
import WebKit
import LocalAuthentication
@testable import Kairo

@MainActor
final class KairoTests: XCTestCase {
    func testFloatingOrbCanReachBothHorizontalEdgesWithoutClipping() {
        let width: CGFloat = 390
        let orbWidth: CGFloat = 132
        let left = FloatingOrbLayout.horizontalOffset(-10_000, containerWidth: width, orbWidth: orbWidth)
        let right = FloatingOrbLayout.horizontalOffset(10_000, containerWidth: width, orbWidth: orbWidth)
        XCTAssertEqual(left, -(width - orbWidth - 24), accuracy: 0.001)
        XCTAssertEqual(right, 0, accuracy: 0.001)
        XCTAssertEqual(width - 12 - orbWidth / 2 + left, 12 + orbWidth / 2, accuracy: 0.001)
        XCTAssertEqual(width - 12 - orbWidth / 2 + right, width - 12 - orbWidth / 2, accuracy: 0.001)
        XCTAssertEqual(FloatingOrbLayout.snappedHorizontalOffset(left, containerWidth: width, orbWidth: orbWidth), left, accuracy: 0.001)
        XCTAssertEqual(FloatingOrbLayout.snappedHorizontalOffset(right, containerWidth: width, orbWidth: orbWidth), right, accuracy: 0.001)
    }

    func testFloatingOrbVerticalOffsetRemainsInsideContainer() {
        let height: CGFloat = 844
        let orbHeight: CGFloat = 34
        XCTAssertEqual(FloatingOrbLayout.verticalOffset(-100, containerHeight: height, orbHeight: orbHeight), 0)
        XCTAssertEqual(FloatingOrbLayout.verticalOffset(10_000, containerHeight: height, orbHeight: orbHeight), height - orbHeight - 16)
    }

    func testSubscriptionPayloadLimitIsEnforcedAtTheBoundary() {
        XCTAssertNoThrow(try ProxyManager.validateSubscriptionPayloadSize(1))
        XCTAssertNoThrow(try ProxyManager.validateSubscriptionPayloadSize(ProxyManager.maximumSubscriptionBytes))
        XCTAssertThrowsError(try ProxyManager.validateSubscriptionPayloadSize(ProxyManager.maximumSubscriptionBytes + 1))
        XCTAssertThrowsError(try ProxyManager.validateSubscriptionPayloadSize(0))
    }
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
        XCTAssertEqual(rec?.sseMetrics?.headersDurationMs, 140)
        XCTAssertEqual(rec?.sseMetrics?.firstChunkMs, 420)
        XCTAssertEqual(rec?.sseMetrics?.totalDurationMs, 3650)
        XCTAssertNil(rec?.xhrMetrics)
        XCTAssertNil(rec?.webSocketMetrics)

        let report = SwitchDiagnostics.shared.exportSanitizedReport()
        XCTAssertFalse(report.contains("SECRET"))
        XCTAssertTrue(report.contains("sse(hdrMs=140,firstMs=420,totalMs=3650"))
    }

    // MARK: - v0.7.2 Final Hardening 回归测试

    func testAppLockControllerFailClosedScenarios() async {
        // 1. 设备认证不可用：必须 Fail-Closed，绝不自动解锁
        let unavailableCtrl = AppLockController(
            faceIDLockEnabled: true,
            evaluator: MockAuthEvaluator(available: false, availabilityError: "未设置面容 ID 或密码", success: true, errorCode: nil, errorMessage: nil)
        )
        XCTAssertFalse(unavailableCtrl.isUnlocked)
        await unavailableCtrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(unavailableCtrl.isUnlocked)
        XCTAssertEqual(unavailableCtrl.failedAttempts, 1)
        XCTAssertNotNil(unavailableCtrl.lockErrorMessage)

        // 2. 用户取消验证：保持锁定并给出明确提示
        let cancelCtrl = AppLockController(
            faceIDLockEnabled: true,
            evaluator: MockAuthEvaluator(available: true, availabilityError: nil, success: false, errorCode: LAError.userCancel.rawValue, errorMessage: "User canceled")
        )
        await cancelCtrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(cancelCtrl.isUnlocked)
        XCTAssertTrue(cancelCtrl.lockErrorMessage?.contains("取消") == true)

        // 3. 多次验证失败：累计失败次数并保持锁定
        let failCtrl = AppLockController(
            faceIDLockEnabled: true,
            evaluator: MockAuthEvaluator(available: true, availabilityError: nil, success: false, errorCode: LAError.authenticationFailed.rawValue, errorMessage: "Auth failed")
        )
        await failCtrl.authenticate(faceIDLockEnabled: true)
        await failCtrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(failCtrl.isUnlocked)
        XCTAssertEqual(failCtrl.failedAttempts, 2)

        // 4. 验证成功 -> 切入后台立即重新锁定 -> 关闭应用锁正常解锁
        let okCtrl = AppLockController(
            faceIDLockEnabled: true,
            evaluator: MockAuthEvaluator(available: true, availabilityError: nil, success: true, errorCode: nil, errorMessage: nil)
        )
        await okCtrl.authenticate(faceIDLockEnabled: true)
        XCTAssertTrue(okCtrl.isUnlocked)
        XCTAssertEqual(okCtrl.failedAttempts, 0)

        okCtrl.handleScenePhase(.background, faceIDLockEnabled: true)
        XCTAssertFalse(okCtrl.isUnlocked)

        okCtrl.syncLockPreference(false)
        XCTAssertTrue(okCtrl.isUnlocked)
    }

    func testPersistenceFailurePreventsOverwriteAndPropagatesError() throws {
        enum MockIOError: Error { case diskFull, decryptFailed }

        // 1. 解密失败时进入锁定态，绝不覆盖旧配置
        let lockedStore = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("locked_spaces_\(UUID().uuidString).json"),
            writeHandler: { _, _ in XCTFail("Should never write while vault is locked") },
            readHandler: { _ in throw MockIOError.decryptFailed }
        )
        XCTAssertNotNil(lockedStore.persistenceError)
        XCTAssertThrowsError(try lockedStore.saveOrThrow())

        // 2. 写入失败时传播错误
        let writeFailStore = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("fail_spaces_\(UUID().uuidString).json"),
            writeHandler: { _, _ in throw MockIOError.diskFull },
            readHandler: { _ in nil }
        )
        XCTAssertThrowsError(try writeFailStore.saveOrThrow())

        // 3. SubscriptionStore setInsecureConfirmed 写入失败时回滚内存状态
        let node = ProxyNode(
            id: UUID(), label: "Insecure-1", kind: .local, proto: "trojan",
            host: "tls.example.com", port: 443, password: "pw",
            tls: true, country: "US", needsCore: true, skipCertVerify: true
        )
        let sub = Subscription(id: UUID(), name: "Sub", url: URL(string: "https://example.com/sub")!, nodes: [node], lastUpdated: Date())
        let initialData = try JSONEncoder().encode([sub])
        var failWrite = false
        let subStore = SubscriptionStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("sub_\(UUID().uuidString).json"),
            writeHandler: { _, _ in if failWrite { throw MockIOError.diskFull } },
            readHandler: { _ in initialData }
        )
        failWrite = true
        XCTAssertThrowsError(try subStore.setInsecureConfirmed(true, for: node.id, in: sub.id))
        XCTAssertEqual(subStore.node(subscriptionID: sub.id, label: "Insecure-1")?.allowInsecureConfirmed, false)
    }

    func testNonActiveSpaceProxyRollbackPreservesActiveSpace() async {
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("nonactive_\(UUID().uuidString).json"),
            writeHandler: { _, _ in },
            readHandler: { _ in nil }
        )
        store.createSpace(name: "Active-A", emoji: "🅰️", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        store.createSpace(name: "Inactive-B", emoji: "🅱️", fingerprint: .defaultEnglish(), proxy: .none, ai: .chatgpt)
        let spaceA = store.spaces[0]
        let spaceB = store.spaces[1]
        store.switchTo(spaceA)

        let badNode = ProxyNode(
            id: UUID(), label: "Bad-NonActive", kind: .http, proto: "http",
            host: "127.0.0.1", port: 59998, tls: false, country: "US", needsCore: false
        )
        do {
            try await store.applyProxy(node: badNode, subscriptionID: UUID(), to: spaceB)
            XCTFail("Expected non-active applyProxy to fail on unreachable port")
        } catch {
            XCTAssertEqual(store.activeSpaceID, spaceA.id)
            let updatedB = store.spaces.first(where: { $0.id == spaceB.id })
            XCTAssertEqual(updatedB?.proxyEnabled, false)
            XCTAssertEqual(updatedB?.proxy.kind, .none)
        }
    }

    func testSwitchDiagnosticsSeparatesXHRAndWebSocketAndDeepRedactsSecrets() {
        SwitchDiagnostics.shared.clear()
        let spaceA = Space(name: "A", emoji: "1️⃣")
        let spaceB = Space(name: "B", emoji: "2️⃣")
        _ = SwitchDiagnostics.shared.beginSwitch(from: spaceA, to: spaceB)

        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "xhr", phase: "xhr_headers", durationMs: 95, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "xhr", phase: "xhr_end", durationMs: 310, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "websocket", phase: "ws_open", durationMs: 120, statusCode: 101, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "websocket", phase: "ws_close", durationMs: 8400, statusCode: 1000, ok: true)
        SwitchDiagnostics.shared.recordError(
            spaceID: spaceB.id,
            category: "chat_err",
            summary: "Failed https://user:pw123@api.example.com/v1/chat?token=SECRET_Q Authorization: Bearer eyJhbGci sk-test1234567890 cookie=sid_xyz"
        )

        let rec = SwitchDiagnostics.shared.switches.last
        XCTAssertNil(rec?.sseMetrics)
        XCTAssertEqual(rec?.xhrMetrics?.headersDurationMs, 95)
        XCTAssertEqual(rec?.xhrMetrics?.totalDurationMs, 310)
        XCTAssertEqual(rec?.webSocketMetrics?.connectDurationMs, 120)
        XCTAssertEqual(rec?.webSocketMetrics?.connectionDurationMs, 8400)
        XCTAssertEqual(rec?.webSocketMetrics?.closeCode, 1000)

        let report = SwitchDiagnostics.shared.exportSanitizedReport()
        XCTAssertFalse(report.contains("SECRET_Q"))
        XCTAssertFalse(report.contains("pw123"))
        XCTAssertFalse(report.contains("eyJhbGci"))
        XCTAssertFalse(report.contains("sk-test1234567890"))
        XCTAssertFalse(report.contains("sid_xyz"))
        XCTAssertTrue(report.contains("xhr(hdrMs=95,totalMs=310"))
        XCTAssertTrue(report.contains("ws(connectMs=120,durMs=8400,closeCode=1000"))
    }

    func testProxyTLSDefaultVerificationAndConfirmedInsecure() throws {
        var node = ProxyNode(
            id: UUID(), label: "TLS-Test", kind: .local, proto: "trojan",
            host: "tls.example.com", port: 443, password: "pw",
            tls: true, country: "US", needsCore: true, skipCertVerify: true
        )
        XCTAssertFalse(node.allowInsecureConfirmed)
        let sigDefault = node.endpointSignature

        // 默认不跳过证书校验，即使订阅写了 skipCertVerify = true
        let defaultJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort, forSpeedTest: false)
        let defaultObj = try XCTSerializationHelper.jsonDict(defaultJSON)
        let defaultOutbound = (defaultObj["outbounds"] as? [[String: Any]])?.first
        let defaultTLS = defaultOutbound?["tls"] as? [String: Any]
        XCTAssertNil(defaultTLS?["insecure"])

        // 仅用户显式确认后才允许 insecure: true
        node.allowInsecureConfirmed = true
        XCTAssertNotEqual(sigDefault, node.endpointSignature)
        let confirmedJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort, forSpeedTest: false)
        let confirmedObj = try XCTSerializationHelper.jsonDict(confirmedJSON)
        let confirmedOutbound = (confirmedObj["outbounds"] as? [[String: Any]])?.first
        let confirmedTLS = confirmedOutbound?["tls"] as? [String: Any]
        XCTAssertEqual(confirmedTLS?["insecure"] as? Bool, true)
    }

    func testHTTPSUpgradeScriptCoversSubresourcesAndExcludesLocalhost() {
        let js = WebViewFactory.httpsUpgradeScriptSource()
        XCTAssertTrue(js.contains("upgrade-insecure-requests"))
        XCTAssertTrue(js.contains("XMLHttpRequest"))
        XCTAssertTrue(js.contains("WebSocket"))
        XCTAssertTrue(js.contains("sendBeacon"))
        XCTAssertTrue(js.contains("MutationObserver"))
        XCTAssertTrue(js.contains("127.0.0.1"))
        XCTAssertTrue(js.contains("localhost"))
    }

    // MARK: - v0.7.3 数据安全与发布质量回归测试

    func testDeleteSpaceAndChangeAIFailureDoNotWipeData() async throws {
        enum MockPersistErr: Error { case ioError }
        var failWrites = false
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("v073_order_\(UUID().uuidString).json"),
            writeHandler: { _, _ in if failWrites { throw MockPersistErr.ioError } },
            readHandler: { _ in nil }
        )
        store.createSpace(name: "KeepLogin", emoji: "🔐", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        let target = try XCTUnwrap(store.spaces.last)
        let ds = WKWebsiteDataStore(forIdentifier: target.dataStoreID)
        defer {
            ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "muse.ai", .path: "/", .name: "session_auth", .value: "keep_me", .secure: "TRUE"
        ]))
        await ds.httpCookieStore.setCookie(cookie)

        // 模拟持久化失败：changeAIOrThrow 必须回滚并保留 Cookie
        failWrites = true
        do {
            try await store.changeAIOrThrow(.chatgpt, homepageURL: nil, for: target)
            XCTFail("Expected changeAIOrThrow to throw on write failure")
        } catch {
            XCTAssertEqual(store.spaces.first(where: { $0.id == target.id })?.ai, .muse)
            let cookies = await ds.httpCookieStore.allCookies()
            XCTAssertTrue(cookies.contains(where: { $0.name == "session_auth" && $0.value == "keep_me" }))
        }

        // deleteSpaceOrThrow 必须回滚并保留空间与 Cookie
        XCTAssertThrowsError(try store.deleteSpaceOrThrow(target))
        XCTAssertTrue(store.spaces.contains(where: { $0.id == target.id }))
        XCTAssertFalse(store.deleteSpace(target))
        XCTAssertTrue(store.spaces.contains(where: { $0.id == target.id }))
        let cookiesAfterFailedDelete = await ds.httpCookieStore.allCookies()
        XCTAssertTrue(cookiesAfterFailedDelete.contains(where: { $0.name == "session_auth" && $0.value == "keep_me" }))
    }

    func testApplyProxyRollbackUsesSpaceLastAppliedNodeSnapshot() async throws {
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("v073_snap_\(UUID().uuidString).json"),
            writeHandler: { _, _ in },
            readHandler: { _ in nil }
        )
        let oldNode = ProxyNode(
            id: UUID(), label: "Old-Snap", kind: .http, proto: "http",
            host: "127.0.0.1", port: 18080, tls: false, country: "US", needsCore: false
        )
        store.createSpace(
            name: "SnapSpace", emoji: "📸", fingerprint: .defaultEnglish(),
            proxy: SpaceStore.proxyConfig(for: oldNode, subscriptionID: UUID(), spaceIndex: 0),
            ai: .muse
        )
        var target = try XCTUnwrap(store.spaces.last)
        target.lastAppliedNode = oldNode
        store.updateSpace(target)

        let badNode = ProxyNode(
            id: UUID(), label: "Bad-New", kind: .http, proto: "http",
            host: "127.0.0.1", port: 59997, tls: false, country: "US", needsCore: false
        )
        do {
            // 不传 previousNode，依赖 Space.lastAppliedNode 快照完成回滚
            try await store.applyProxy(node: badNode, subscriptionID: UUID(), to: target, previousNode: nil)
            XCTFail("Expected applyProxy to fail on unreachable port")
        } catch {
            let current = try XCTUnwrap(store.spaces.first(where: { $0.id == target.id }))
            XCTAssertEqual(current.lastAppliedNode?.label, "Old-Snap")
        }
    }

    func testSecureFileStoreMissingKeyDoesNotAutoRegenerateOverEncryptedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v073_sec_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("spaces.json")

        let key = Data((0..<32).map { UInt8($0) })
        let validProvider = MockKeychainProvider(status: errSecSuccess, key: key)
        let plain = Data(#"[{"name":"ok"}]"#.utf8)
        try SecureFileStore.write(plain, to: fileURL, keyProvider: validProvider)
        let originalCiphertext = try Data(contentsOf: fileURL)

        let lostProvider = MockKeychainProvider(status: errSecItemNotFound, key: nil)
        XCTAssertThrowsError(try SecureFileStore.read(from: fileURL, keyProvider: lostProvider)) { err in
            XCTAssertEqual(err as? SecureFileStore.StoreError, .keyMissing)
        }
        XCTAssertEqual(lostProvider.saveCount, 0)

        XCTAssertThrowsError(try SecureFileStore.write(Data("overwrite".utf8), to: fileURL, keyProvider: lostProvider)) { err in
            XCTAssertEqual(err as? SecureFileStore.StoreError, .keyMissing)
        }
        XCTAssertEqual(lostProvider.saveCount, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), originalCiphertext)
    }

    func testSpaceStoreRestoresLastUsedSpaceOnRelaunch() {
        var persisted: Data?
        let dummyURL = FileManager.default.temporaryDirectory.appendingPathComponent("v073_relaunch_\(UUID().uuidString).json")
        let store1 = SpaceStore(
            fileURL: dummyURL,
            writeHandler: { data, _ in persisted = data },
            readHandler: { _ in persisted }
        )
        store1.createSpace(name: "S1", emoji: "1️⃣", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        store1.createSpace(name: "S2", emoji: "2️⃣", fingerprint: .defaultEnglish(), proxy: .none, ai: .chatgpt)
        store1.createSpace(name: "S3", emoji: "3️⃣", fingerprint: .defaultEnglish(), proxy: .none, ai: .claude)
        let space2 = store1.spaces[1]
        store1.switchTo(space2)
        XCTAssertEqual(store1.activeSpaceID, space2.id)

        let relaunched = SpaceStore(
            fileURL: dummyURL,
            writeHandler: { data, _ in persisted = data },
            readHandler: { _ in persisted }
        )
        XCTAssertEqual(relaunched.activeSpaceID, space2.id)
    }

    func testSwitchDiagnosticsSeparatesFetchFromSSEAndTracksWebSocketOpenDuration() {
        SwitchDiagnostics.shared.clear()
        let spaceA = Space(name: "A", emoji: "1️⃣")
        let spaceB = Space(name: "B", emoji: "2️⃣")
        _ = SwitchDiagnostics.shared.beginSwitch(from: spaceA, to: spaceB)

        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "fetch", phase: "fetch_headers", durationMs: 65, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "fetch", phase: "fetch_end", durationMs: 110, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "sse_headers", durationMs: 180, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "sse_first_chunk", durationMs: 410, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "sse", phase: "sse_end", durationMs: 2500, statusCode: 200, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "websocket", phase: "ws_open", durationMs: 85, statusCode: 101, ok: true)
        SwitchDiagnostics.shared.recordChatTransportMetadata(spaceID: spaceB.id, transport: "websocket", phase: "ws_close", durationMs: 12400, statusCode: 1000, ok: true)

        let rec = SwitchDiagnostics.shared.switches.last
        XCTAssertEqual(rec?.fetchMetrics?.headersDurationMs, 65)
        XCTAssertEqual(rec?.fetchMetrics?.totalDurationMs, 110)
        XCTAssertEqual(rec?.sseMetrics?.headersDurationMs, 180)
        XCTAssertEqual(rec?.sseMetrics?.firstChunkMs, 410)
        XCTAssertEqual(rec?.sseMetrics?.totalDurationMs, 2500)
        XCTAssertEqual(rec?.webSocketMetrics?.connectDurationMs, 85)
        XCTAssertEqual(rec?.webSocketMetrics?.connectionDurationMs, 12400)
        XCTAssertEqual(rec?.webSocketMetrics?.closeCode, 1000)
    }
    // MARK: - v0.7.5 核心修复与安全加固测试

    func testFaceIDCapabilityAndVerifyIdentityNowFailClosed() async {
        let cancelEval = MockAuthEvaluator(
            available: true,
            availabilityError: nil,
            success: false,
            errorCode: LAError.userCancel.rawValue,
            errorMessage: "User canceled",
            biometryAvailable: true,
            biometryKind: .faceID
        )
        let ctrl = AppLockController(faceIDLockEnabled: true, evaluator: cancelEval)
        XCTAssertTrue(ctrl.capabilityStatus().biometryAvailable)
        XCTAssertEqual(ctrl.capabilityStatus().biometryKind, .faceID)

        await ctrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(ctrl.isUnlocked)
        XCTAssertEqual(ctrl.failedAttempts, 1)

        let verifyRes = await ctrl.verifyIdentityNow()
        XCTAssertFalse(verifyRes.success)

        let lockoutEval = MockAuthEvaluator(
            available: true,
            availabilityError: nil,
            success: false,
            errorCode: LAError.biometryLockout.rawValue,
            errorMessage: "Biometry is locked out",
            biometryAvailable: false,
            biometryKind: .faceID
        )
        let lockoutCtrl = AppLockController(faceIDLockEnabled: true, evaluator: lockoutEval)
        await lockoutCtrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(lockoutCtrl.isUnlocked)
        XCTAssertTrue(lockoutCtrl.lockErrorMessage?.contains("设备密码") == true)
    }

    func testExternalVPNDetectionDistinguishesThreeStates() {
        let cleanSnap = ProxyManager.SystemNetworkSnapshot(
            scopedProxyInterfaces: [],
            runningTunnelInterfaces: [],
            httpProxyEnabled: false,
            httpsProxyEnabled: false,
            socksProxyEnabled: false,
            pacEnabled: false,
            scopedDictAvailable: true,
            ifaddrsAvailable: true
        )
        let cleanReport = ProxyManager.evaluateExternalVPN(snapshot: cleanSnap)
        XCTAssertEqual(cleanReport.state, .notDetected)
        XCTAssertTrue(cleanReport.summary.contains("不代表绝对安全"))

        let suspectedSnap = ProxyManager.SystemNetworkSnapshot(
            scopedProxyInterfaces: ["utun4"],
            runningTunnelInterfaces: ["utun4"],
            httpProxyEnabled: false,
            httpsProxyEnabled: false,
            socksProxyEnabled: false,
            pacEnabled: false,
            scopedDictAvailable: true,
            ifaddrsAvailable: true
        )
        let suspectedReport = ProxyManager.evaluateExternalVPN(snapshot: suspectedSnap)
        XCTAssertEqual(suspectedReport.state, .suspected)
        XCTAssertEqual(suspectedReport.interfaces, ["utun4"])
        XCTAssertTrue(suspectedReport.limitations.contains(where: { $0.contains("iCloud") }))

        let unknownSnap = ProxyManager.SystemNetworkSnapshot(
            scopedProxyInterfaces: [],
            runningTunnelInterfaces: [],
            httpProxyEnabled: false,
            httpsProxyEnabled: false,
            socksProxyEnabled: false,
            pacEnabled: false,
            scopedDictAvailable: false,
            ifaddrsAvailable: false
        )
        let unknownReport = ProxyManager.evaluateExternalVPN(snapshot: unknownSnap)
        XCTAssertEqual(unknownReport.state, .unknown)
    }

    func testRecoverProxyWhenAlreadyEnabledStillVerifiesAndFailsClosed() async throws {
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("v075_recover_\(UUID().uuidString).json"),
            writeHandler: { _, _ in },
            readHandler: { _ in nil }
        )
        let subStore = SubscriptionStore()
        let deadNode = ProxyNode(
            id: UUID(), label: "Dead-HTTP", kind: .http, proto: "http",
            host: "127.0.0.1", port: 59996, tls: false, country: "US", needsCore: false
        )
        let cfg = SpaceStore.proxyConfig(for: deadNode, subscriptionID: UUID(), spaceIndex: 0)
        store.createSpace(
            name: "BrokenEnabled", emoji: "🛠️",
            fingerprint: .defaultEnglish(), proxy: cfg, ai: .muse
        )
        let space = try XCTUnwrap(store.spaces.last)
        XCTAssertTrue(space.proxyEnabled)

        let ds = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        defer {
            ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }

        let result = await store.recoverProxy(for: space.id, subscriptionStore: subStore)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(ds.proxyConfigurations.isEmpty, "Failed recovery must never leave direct or stale proxy binding")
    }

    func testRecoverProxyDeduplicatesConcurrentCallsAndIsolatesOtherSpaces() async throws {
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("v075_iso_\(UUID().uuidString).json"),
            writeHandler: { _, _ in },
            readHandler: { _ in nil }
        )
        let subStore = SubscriptionStore()
        let deadNode = ProxyNode(
            id: UUID(), label: "Dead-S1", kind: .http, proto: "http",
            host: "127.0.0.1", port: 59995, tls: false, country: "US", needsCore: false
        )
        let validOtherNode = ProxyNode(
            id: UUID(), label: "Valid-S2", kind: .http, proto: "http",
            host: "127.0.0.1", port: 18080, tls: false, country: "US", needsCore: false
        )
        store.createSpace(
            name: "S1", emoji: "1️⃣", fingerprint: .defaultEnglish(),
            proxy: SpaceStore.proxyConfig(for: deadNode, subscriptionID: UUID(), spaceIndex: 0), ai: .muse
        )
        store.createSpace(
            name: "S2", emoji: "2️⃣", fingerprint: .defaultEnglish(),
            proxy: SpaceStore.proxyConfig(for: validOtherNode, subscriptionID: UUID(), spaceIndex: 1), ai: .chatgpt
        )
        let s1 = store.spaces[0]
        let s2 = store.spaces[1]

        let ds1 = WKWebsiteDataStore(forIdentifier: s1.dataStoreID)
        let ds2 = WKWebsiteDataStore(forIdentifier: s2.dataStoreID)
        defer {
            ds1.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
            ds2.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        let s2Cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "chatgpt.com", .path: "/", .name: "s2_session", .value: "intact_token", .secure: "TRUE"
        ]))
        await ds2.httpCookieStore.setCookie(s2Cookie)
        ds2.proxyConfigurations = try ProxyManager.proxyConfigurations(for: s2.proxy)

        async let r1 = store.recoverProxy(for: s1.id, subscriptionStore: subStore)
        async let r2 = store.recoverProxy(for: s1.id, subscriptionStore: subStore)
        let (res1, res2) = await (r1, r2)
        XCTAssertEqual(res1.spaceID, s1.id)
        XCTAssertEqual(res2.spaceID, s1.id)
        XCTAssertEqual(res1.succeeded, res2.succeeded)
        XCTAssertFalse(res1.succeeded)

        // S2 的数据仓库、Cookie 与代理绑定必须完全不受 S1 恢复影响
        XCTAssertFalse(ds2.proxyConfigurations.isEmpty)
        let s2Cookies = await ds2.httpCookieStore.allCookies()
        XCTAssertTrue(s2Cookies.contains(where: { $0.name == "s2_session" && $0.value == "intact_token" }))
    }

    func testLayeredHealthReportForOfflineSpace() async throws {
        let space = Space(name: "OfflineSpace", emoji: "🚫", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        let ds = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        defer {
            ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        let report = await ProxyManager.diagnoseLayeredHealth(
            for: space,
            dataStore: ds,
            coreAlive: false,
            coreError: nil,
            networkChanged: false
        )
        XCTAssertEqual(report.coreRunning.status, .warning)
        XCTAssertEqual(report.nodeReachable.status, .warning)
        XCTAssertEqual(report.webKitBound.status, .warning)
        XCTAssertEqual(report.networkChanged.status, .healthy)
    }
    func testAppLockControllerDeduplicatesUnavailableColdStartAttempts() async {
        let eval = MockAuthEvaluator(
            available: false,
            availabilityError: "未设置面容 ID 或设备密码",
            success: false,
            errorCode: nil,
            errorMessage: nil,
            biometryAvailable: false,
            biometryKind: .none
        )
        let ctrl = AppLockController(faceIDLockEnabled: true, evaluator: eval)
        await ctrl.authenticate(faceIDLockEnabled: true)
        await ctrl.authenticate(faceIDLockEnabled: true)
        XCTAssertFalse(ctrl.isUnlocked)
        XCTAssertEqual(ctrl.failedAttempts, 1)
    }

    func testWebViewFactoryClearsProxyWhenProxyDisabled() throws {
        let node = ProxyNode(
            id: UUID(), label: "DisabledNode", kind: .http, proto: "http",
            host: "127.0.0.1", port: 18080, tls: false, country: "US", needsCore: false
        )
        var space = Space(
            name: "DisabledProxySpace", emoji: "🛡️",
            fingerprint: .defaultEnglish(),
            proxy: SpaceStore.proxyConfig(for: node, subscriptionID: UUID(), spaceIndex: 0),
            ai: .muse
        )
        space.proxyEnabled = false
        let ds = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        defer {
            ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        ds.proxyConfigurations = try ProxyManager.proxyConfigurations(for: space.proxy)
        XCTAssertFalse(ds.proxyConfigurations.isEmpty)

        _ = WebViewFactory.makeWebView(for: space)
        XCTAssertTrue(ds.proxyConfigurations.isEmpty)
    }

    func testBrowserStateAttemptGenerationBumpsOnRetryAndSwitch() {
        let state = BrowserState()
        let g0 = state.proxyAttemptGeneration
        state.bumpProxyAttemptGeneration()
        XCTAssertEqual(state.proxyAttemptGeneration, g0 + 1)
        state.prepareForSpaceSwitch(homepageURL: "https://chatgpt.com/")
        XCTAssertEqual(state.proxyAttemptGeneration, g0 + 2)
    }
}

private final class MockKeychainProvider: KeychainKeyProviding {
    let status: OSStatus
    let key: Data?
    var saveCount = 0

    init(status: OSStatus, key: Data?) {
        self.status = status
        self.key = key
    }

    func loadKey(service: String, account: String) -> (status: OSStatus, data: Data?) {
        (status, key)
    }

    func saveKey(_ key: Data, service: String, account: String) -> OSStatus {
        saveCount += 1
        return errSecSuccess
    }
}

private struct MockAuthEvaluator: AuthPolicyEvaluating {
    let available: Bool
    let availabilityError: String?
    let success: Bool
    let errorCode: Int?
    let errorMessage: String?
    var biometryAvailable: Bool = true
    var biometryKind: BiometricKind = .faceID

    func capabilityStatus() -> AuthCapabilityStatus {
        AuthCapabilityStatus(
            biometryAvailable: biometryAvailable,
            devicePasscodeAvailable: available,
            biometryKind: biometryKind,
            detail: biometryAvailable ? "\(biometryKind.rawValue) 可用" : (availabilityError ?? "不可用")
        )
    }

    func canEvaluateDeviceOwnerAuth() -> (available: Bool, errorMessage: String?) {
        (available, availabilityError)
    }

    func evaluateDeviceOwnerAuth(reason: String) async -> (success: Bool, errorCode: Int?, errorMessage: String?) {
        (success, errorCode, errorMessage)
    }
}

private enum XCTSerializationHelper {
    static func jsonDict(_ text: String) throws -> [String: Any] {
        let data = try XCTUnwrap(text.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
