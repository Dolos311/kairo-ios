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

        XCTAssertFalse(ProxyManager.isTunnelInterfaceName("ipsec2"))
        XCTAssertFalse(ProxyManager.isTunnelInterfaceName("ipsec3"))
        XCTAssertTrue(ProxyManager.isTunnelInterfaceName("utun4"))
        XCTAssertTrue(ProxyManager.isTunnelInterfaceName("ppp0"))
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
    func testRoutableTunnelAddressFiltersLinkLocalAndLoopback() {
        var v4Loopback = sockaddr_in()
        v4Loopback.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "127.0.0.1", &v4Loopback.sin_addr)
        let isLoopbackRoutable = withUnsafePointer(to: &v4Loopback) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ProxyManager.isRoutableTunnelAddress($0) }
        }
        XCTAssertFalse(isLoopbackRoutable)

        var v4LinkLocal = sockaddr_in()
        v4LinkLocal.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "169.254.10.1", &v4LinkLocal.sin_addr)
        let isV4LLRoutable = withUnsafePointer(to: &v4LinkLocal) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ProxyManager.isRoutableTunnelAddress($0) }
        }
        XCTAssertFalse(isV4LLRoutable)

        var v4Tunnel = sockaddr_in()
        v4Tunnel.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, "10.0.0.2", &v4Tunnel.sin_addr)
        let isV4TunnelRoutable = withUnsafePointer(to: &v4Tunnel) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ProxyManager.isRoutableTunnelAddress($0) }
        }
        XCTAssertTrue(isV4TunnelRoutable)

        var v6LinkLocal = sockaddr_in6()
        v6LinkLocal.sin6_family = sa_family_t(AF_INET6)
        inet_pton(AF_INET6, "fe80::1", &v6LinkLocal.sin6_addr)
        let isV6LLRoutable = withUnsafePointer(to: &v6LinkLocal) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ProxyManager.isRoutableTunnelAddress($0) }
        }
        XCTAssertFalse(isV6LLRoutable)

        var v6Tunnel = sockaddr_in6()
        v6Tunnel.sin6_family = sa_family_t(AF_INET6)
        inet_pton(AF_INET6, "fd00::1", &v6Tunnel.sin6_addr)
        let isV6TunnelRoutable = withUnsafePointer(to: &v6Tunnel) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ProxyManager.isRoutableTunnelAddress($0) }
        }
        XCTAssertTrue(isV6TunnelRoutable)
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

@MainActor
final class KairoP0StorageTests: XCTestCase {
    func testSecureFileStoreEncryptsAndDecryptsRoundTrip() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let url = dir.appendingPathComponent("spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x11, count: 32))
        let payload = Data("{\"ok\":true}".utf8)

        try SecureFileStore.write(payload, to: url, keyProvider: keyProvider)
        XCTAssertTrue(SecureFileStore.isEncrypted(url))
        let raw = try Data(contentsOf: url)
        XCTAssertTrue(raw.starts(with: Data("MUSESPACES1".utf8)))
        XCTAssertNotEqual(raw, payload)

        let decrypted = try SecureFileStore.read(from: url, keyProvider: keyProvider)
        XCTAssertEqual(decrypted, payload)
    }

    func testSecureFileStoreRejectsInvalidEnvelopeWithoutOverwriting() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let url = dir.appendingPathComponent("spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x12, count: 32))
        let bad = Data("MUSESPACES1not-a-valid-sealed-box".utf8)
        try bad.write(to: url)

        XCTAssertThrowsError(try SecureFileStore.read(from: url, keyProvider: keyProvider)) { error in
            XCTAssertEqual(error as? SecureFileStore.StoreError, .invalidEnvelope)
        }
        XCTAssertEqual(try Data(contentsOf: url), bad)
    }

    func testSpaceStoreMigratesLegacyPlaintextJSONToEncryptedPrimary() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x21, count: 32))

        let space = Space(name: "P0-Plaintext")
        let plaintext = try JSONEncoder().encode([space])
        try plaintext.write(to: legacyURL)
        XCTAssertFalse(SecureFileStore.isEncrypted(legacyURL))

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.spaces.first?.id, space.id)
        XCTAssertTrue(SecureFileStore.isEncrypted(primaryURL))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreMigratesFromLegacyAndCleansUpAfterVerification() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x22, count: 32))

        let space = Space(name: "P0-Migrate")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.spaces.count, 1)
        XCTAssertEqual(store.spaces.first?.id, space.id)
        XCTAssertTrue(fm.fileExists(atPath: primaryURL.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreRecoversFromValidLegacyWhenPrimaryIsCorrupted() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x33, count: 32))

        let space = Space(name: "P0-Recover")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)
        try Data("MUSESPACES1corrupted".utf8).write(to: primaryURL)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.spaces.count, 1)
        XCTAssertEqual(store.spaces.first?.id, space.id)
        XCTAssertTrue(fm.fileExists(atPath: primaryURL.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreRecoversAfterInterruptedMigrationRestart() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x34, count: 32))

        let space = Space(name: "P0-Interrupted")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)
        // 模拟迁移写入中断：新文件仅写入截断的半截密文，旧文件仍完整
        let fullLegacyBytes = try Data(contentsOf: legacyURL)
        try fullLegacyBytes.prefix(18).write(to: primaryURL)

        let restartedStore = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(restartedStore.persistenceError)
        XCTAssertEqual(restartedStore.spaces.first?.id, space.id)
        XCTAssertTrue(SecureFileStore.isEncrypted(primaryURL))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreRepeatedLaunchIsIdempotentAndPreservesData() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x35, count: 32))

        let space = Space(name: "P0-Idempotent")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)

        let firstLaunch = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )
        XCTAssertEqual(firstLaunch.spaces.count, 1)

        let secondLaunch = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )
        XCTAssertNil(secondLaunch.persistenceError)
        XCTAssertEqual(secondLaunch.spaces.count, 1)
        XCTAssertEqual(secondLaunch.spaces.first?.id, space.id)
    }

    func testSpaceStoreRollsBackAndPreservesLegacyOnWriteFailure() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x36, count: 32))

        let space = Space(name: "P0-WriteFail")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { _, _ in throw SecureFileStore.StoreError.writeFailed("disk full") },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(store.spaces.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreKeepsLegacyWhenVerificationReadBackFails() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x37, count: 32))

        let space = Space(name: "P0-VerifyFail")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: keyProvider)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in
                if url == primaryURL { return nil }
                return try SecureFileStore.read(from: url, keyProvider: keyProvider)
            }
        )

        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStoreLocksAndPreservesBothFilesWhenBothAreCorrupted() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        try Data("MUSESPACES1bad-legacy".utf8).write(to: legacyURL)
        try Data("MUSESPACES1bad-primary".utf8).write(to: primaryURL)

        let store = SpaceStore(fileURL: primaryURL, legacyFileURL: legacyURL)
        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(store.spaces.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: primaryURL.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
    }

    func testSpaceStorePreservesLegacyWhenKeychainKeyIsMissing() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let writerKey = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x44, count: 32))
        let emptyKey = MockKeychainProvider(status: errSecItemNotFound, key: nil)

        let space = Space(name: "P0-KeyMissing")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: legacyURL, keyProvider: writerKey)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: emptyKey) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: emptyKey) }
        )

        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
        XCTAssertFalse(fm.fileExists(atPath: primaryURL.path))
    }

    func testProtectedConfigDirectoryExcludesFromBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: dir) }

        try SecureFileStore.ensureProtectedDirectory(dir)
        let values = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testCrashTraceLogLivesInApplicationSupportAndRotates() throws {
        let fm = FileManager.default
        let logURL = CrashTrace.logURL()
        XCTAssertFalse(logURL.path.contains("/Documents/"))
        XCTAssertTrue(logURL.path.contains("/Application Support/Kairo/Logs/"))

        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let testLog = tempDir.appendingPathComponent("Kairo-trace.log")
        let big = String(repeating: "A", count: 200)
        CrashTrace.writeLine(big, to: testLog, maxBytes: 128)
        CrashTrace.writeLine("reset", to: testLog, maxBytes: 128)
        let content = try String(contentsOf: testLog, encoding: .utf8)
        XCTAssertTrue(content.contains("reset"))
        XCTAssertFalse(content.contains(big))

        // 7 天内活跃日志不应被过期清理误删
        CrashTrace.writeLine("active", to: testLog, maxBytes: 131_072, maxAgeSeconds: 7 * 24 * 3600, now: Date())
        let activeContent = try String(contentsOf: testLog, encoding: .utf8)
        XCTAssertTrue(activeContent.contains("reset"))
        XCTAssertTrue(activeContent.contains("active"))
    }

    func testCrashTraceMigrationDoesNotOverwriteExistingNewLog() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let target = tempDir.appendingPathComponent("new/Kairo-trace.log")
        let legacy = tempDir.appendingPathComponent("old/Kairo-trace.log")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)

        let newLog = "[2026-12-05T10:00:00Z] new-log-content\n"
        let oldLog = "[2026-12-05T09:00:00Z] old-log-content\n"
        try Data(newLog.utf8).write(to: target)
        try Data(oldLog.utf8).write(to: legacy)

        let outcome = CrashTrace.migrateLegacyLogIfNeeded(to: target, legacyURL: legacy)
        XCTAssertEqual(outcome, .keptExistingValidTarget(cleanedLegacy: true))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), newLog)
        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
    }

    func testPrimaryPlaintextWithValidLegacyEncryptsAndVerifiesBeforeDeletingLegacy() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x51, count: 32))

        let space = Space(name: "P0-PlaintextPrimary")
        let json = try JSONEncoder().encode([space])
        try json.write(to: primaryURL)
        try SecureFileStore.write(json, to: legacyURL, keyProvider: keyProvider)
        XCTAssertFalse(SecureFileStore.isEncrypted(primaryURL))

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.spaces.first?.id, space.id)
        XCTAssertTrue(SecureFileStore.isEncrypted(primaryURL))
        XCTAssertFalse(fm.fileExists(atPath: legacyURL.path))
    }

    func testPrimaryPlaintextKeepsLegacyWhenEncryptionWriteFails() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x52, count: 32))

        let space = Space(name: "P0-PlaintextWriteFail")
        let json = try JSONEncoder().encode([space])
        try json.write(to: primaryURL)
        try SecureFileStore.write(json, to: legacyURL, keyProvider: keyProvider)

        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { _, _ in throw SecureFileStore.StoreError.encryptionFailed },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
    }

    func testPrimaryPlaintextKeepsLegacyWhenVerificationReadBackFails() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let legacyURL = dir.appendingPathComponent("legacy-spaces.json")
        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x53, count: 32))

        let space = Space(name: "P0-PlaintextReadBackFail")
        let json = try JSONEncoder().encode([space])
        try json.write(to: primaryURL)
        try SecureFileStore.write(json, to: legacyURL, keyProvider: keyProvider)

        var primaryReads = 0
        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: legacyURL,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in
                if url == primaryURL {
                    primaryReads += 1
                    if primaryReads >= 2 { return nil }
                }
                return try SecureFileStore.read(from: url, keyProvider: keyProvider)
            }
        )

        XCTAssertNotNil(store.persistenceError)
        XCTAssertTrue(fm.fileExists(atPath: legacyURL.path))
    }

    func testEncryptedPrimaryDoesNotReMigrateOnRepeatedLaunch() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let primaryURL = dir.appendingPathComponent("primary-spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x54, count: 32))
        let space = Space(name: "P0-NoReMigrate")
        try SecureFileStore.write(try JSONEncoder().encode([space]), to: primaryURL, keyProvider: keyProvider)

        var writeCount = 0
        let store = SpaceStore(
            fileURL: primaryURL,
            legacyFileURL: dir.appendingPathComponent("nonexistent.json"),
            writeHandler: { data, url in
                writeCount += 1
                try SecureFileStore.write(data, to: url, keyProvider: keyProvider)
            },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )

        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(store.spaces.first?.id, space.id)
        XCTAssertEqual(writeCount, 0)
    }

    func testCrashTraceKeepsLegacyWhenNewLogIsEmptyOrCorrupted() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let emptyTarget = tempDir.appendingPathComponent("empty/Kairo-trace.log")
        let legacy1 = tempDir.appendingPathComponent("old1/Kairo-trace.log")
        try fm.createDirectory(at: emptyTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacy1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: emptyTarget)
        try Data("[2026-12-05T09:00:00Z] valid-old-log\n".utf8).write(to: legacy1)

        let out1 = CrashTrace.migrateLegacyLogIfNeeded(to: emptyTarget, legacyURL: legacy1)
        XCTAssertEqual(out1, .skippedInvalidTarget)
        XCTAssertTrue(fm.fileExists(atPath: legacy1.path))

        let badTarget = tempDir.appendingPathComponent("bad/Kairo-trace.log")
        let legacy2 = tempDir.appendingPathComponent("old2/Kairo-trace.log")
        try fm.createDirectory(at: badTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacy2.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0xFF, 0xFE, 0xFD]).write(to: badTarget)
        try Data("[2026-12-05T09:00:01Z] valid-old-log-2\n".utf8).write(to: legacy2)

        let out2 = CrashTrace.migrateLegacyLogIfNeeded(to: badTarget, legacyURL: legacy2)
        XCTAssertEqual(out2, .skippedInvalidTarget)
        XCTAssertTrue(fm.fileExists(atPath: legacy2.path))
    }

    func testCrashTraceEnforcesStrictMaxBytesOnOversizedSingleLine() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let testLog = tempDir.appendingPathComponent("Kairo-trace.log")
        let oversized = String(repeating: "日志", count: 90_000)
        CrashTrace.writeLine(oversized, to: testLog, maxBytes: CrashTrace.maxBytes)

        let raw = try Data(contentsOf: testLog)
        XCTAssertLessThanOrEqual(raw.count, CrashTrace.maxBytes)
        XCTAssertNotNil(String(data: raw, encoding: .utf8))
    }

    func testSubscriptionStoreMigrationIntegrityKeyMissingCorruptionAndIdempotency() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x61, count: 32))
        let node = ProxyNode(
            label: "US-Node-1",
            kind: .vless,
            host: "example.com",
            port: 443,
            password: "secret-uuid",
            country: "US"
        )
        let sub = Subscription(
            id: UUID(),
            name: "TestSub",
            url: URL(string: "https://example.com/sub")!,
            lastUpdated: Date(),
            nodes: [node],
            skippedCount: 0,
            autoUpdateHours: 12
        )

        // 1 & 2. 旧订阅迁移 + 节点凭证完整性
        let legacy1 = dir.appendingPathComponent("legacy-sub1.json")
        let primary1 = dir.appendingPathComponent("primary-sub1.json")
        try SecureFileStore.write(try JSONEncoder().encode([sub]), to: legacy1, keyProvider: keyProvider)

        let store1 = SubscriptionStore(
            fileURL: primary1,
            legacyFileURL: legacy1,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )
        XCTAssertNil(store1.persistenceError)
        XCTAssertEqual(store1.subscriptions.count, 1)
        XCTAssertEqual(store1.subscriptions.first?.nodes.first?.password, "secret-uuid")
        XCTAssertFalse(fm.fileExists(atPath: legacy1.path))

        // 5. 重复启动幂等
        let store1Again = SubscriptionStore(
            fileURL: primary1,
            legacyFileURL: legacy1,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: keyProvider) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: keyProvider) }
        )
        XCTAssertNil(store1Again.persistenceError)
        XCTAssertEqual(store1Again.subscriptions.first?.nodes.first?.label, "US-Node-1")

        // 3. Keychain 密钥缺失锁定写入
        let emptyKey = MockKeychainProvider(status: errSecItemNotFound, key: nil)
        let lockedStore = SubscriptionStore(
            fileURL: primary1,
            legacyFileURL: nil,
            writeHandler: { data, url in try SecureFileStore.write(data, to: url, keyProvider: emptyKey) },
            readHandler: { url in try SecureFileStore.read(from: url, keyProvider: emptyKey) }
        )
        XCTAssertNotNil(lockedStore.persistenceError)
        XCTAssertThrowsError(try lockedStore.saveOrThrow())

        // 4. 双文件损坏保留两份文件
        let badPrimary = dir.appendingPathComponent("bad-primary-sub.json")
        let badLegacy = dir.appendingPathComponent("bad-legacy-sub.json")
        try Data("MUSESPACES1bad1".utf8).write(to: badPrimary)
        try Data("MUSESPACES1bad2".utf8).write(to: badLegacy)
        let badStore = SubscriptionStore(fileURL: badPrimary, legacyFileURL: badLegacy)
        XCTAssertNotNil(badStore.persistenceError)
        XCTAssertTrue(fm.fileExists(atPath: badPrimary.path))
        XCTAssertTrue(fm.fileExists(atPath: badLegacy.path))
    }


    func testCrashTraceRejectsMalformedNonTimestampedLogFiles() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let plainTextURL = tempDir.appendingPathComponent("plain.log")
        try Data("arbitrary readable text without timestamp\n".utf8).write(to: plainTextURL)
        XCTAssertFalse(CrashTrace.isValidLogFile(plainTextURL))

        let badTimestampURL = tempDir.appendingPathComponent("bad-ts.log")
        try Data("[not-a-date] step\n".utf8).write(to: badTimestampURL)
        XCTAssertFalse(CrashTrace.isValidLogFile(badTimestampURL))

        let nulURL = tempDir.appendingPathComponent("nul.log")
        try Data("[2026-12-05T10:00:00Z] step\0\n".utf8).write(to: nulURL)
        XCTAssertFalse(CrashTrace.isValidLogFile(nulURL))

        let badFirstLineMultiURL = tempDir.appendingPathComponent("bad-first-line.log")
        try Data("arbitrary-unformatted-first-line\n[2026-12-05T10:00:01Z] step-2\n".utf8).write(to: badFirstLineMultiURL)
        XCTAssertFalse(CrashTrace.isValidLogFile(badFirstLineMultiURL))

        let validURL = tempDir.appendingPathComponent("valid.log")
        try Data("[2026-12-05T10:00:00Z] step-1\n[2026-12-05T10:00:01Z] step-2\n".utf8).write(to: validURL)
        XCTAssertTrue(CrashTrace.isValidLogFile(validURL))
    }

    func testCrashTraceWriteLineRefusesToAppendOrOverwriteInvalidExistingLog() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let invalidExisting = tempDir.appendingPathComponent("invalid-existing.log")
        let originalBytes = Data("corrupted-non-timestamped-header\n".utf8)
        try originalBytes.write(to: invalidExisting)

        let wrote = CrashTrace.writeLine("new-entry", to: invalidExisting)
        XCTAssertFalse(wrote)
        XCTAssertEqual(CrashTrace.lastError, .invalidTargetLog)
        XCTAssertEqual(try Data(contentsOf: invalidExisting), originalBytes)
    }

    func testCrashTraceMigrationVerifiesExpectedContentAndPreservesLegacyOnFormatMismatch() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // 1. 新目标为可读但非日志格式文本时，不得误删旧日志也不得覆盖新目标
        let unreadableFormatTarget = tempDir.appendingPathComponent("bad-format/Kairo-trace.log")
        let legacyKeep = tempDir.appendingPathComponent("old-keep/Kairo-trace.log")
        try fm.createDirectory(at: unreadableFormatTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyKeep.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("readable-but-not-a-valid-log".utf8).write(to: unreadableFormatTarget)
        try Data("[2026-12-05T10:00:00Z] keep-me\n".utf8).write(to: legacyKeep)

        let skipOutcome = CrashTrace.migrateLegacyLogIfNeeded(to: unreadableFormatTarget, legacyURL: legacyKeep)
        XCTAssertEqual(skipOutcome, .skippedInvalidTarget)
        XCTAssertEqual(try String(contentsOf: unreadableFormatTarget, encoding: .utf8), "readable-but-not-a-valid-log")
        XCTAssertTrue(fm.fileExists(atPath: legacyKeep.path))

        // 2. 正常迁移（含超限截断）后，目标文件必须与 expectedMigratedData 完全一致
        let targetOK = tempDir.appendingPathComponent("ok/Kairo-trace.log")
        let legacyOK = tempDir.appendingPathComponent("old-ok/Kairo-trace.log")
        try fm.createDirectory(at: legacyOK.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line1 = "[2026-12-05T10:00:00Z] first-entry-should-trim\n"
        let line2 = "[2026-12-05T10:00:01Z] second-entry-kept\n"
        let oldData = Data((line1 + line2).utf8)
        try oldData.write(to: legacyOK)
        let expected = try XCTUnwrap(CrashTrace.expectedMigratedData(from: oldData, maxBytes: line2.utf8.count + 10))

        let migratedOutcome = CrashTrace.migrateLegacyLogIfNeeded(to: targetOK, legacyURL: legacyOK, maxBytes: line2.utf8.count + 10)
        XCTAssertEqual(migratedOutcome, .migrated)
        XCTAssertEqual(try Data(contentsOf: targetOK), expected)
        XCTAssertFalse(fm.fileExists(atPath: legacyOK.path))
    }

    func testCrashTraceProtectionFailureDoesNotSilentlySucceedOrDeleteLegacy() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let target = tempDir.appendingPathComponent("prot/Kairo-trace.log")
        let legacy = tempDir.appendingPathComponent("old-prot/Kairo-trace.log")
        try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[2026-12-05T10:00:00Z] protected-check\n".utf8).write(to: legacy)

        let failOutcome = CrashTrace.migrateLegacyLogIfNeeded(
            to: target,
            legacyURL: legacy,
            attributeApplier: { _ in throw CrashTrace.LogError.protectionFailed("mock protection error") }
        )
        XCTAssertEqual(failOutcome, .failed(.protectionFailed("mock protection error")))
        XCTAssertEqual(CrashTrace.lastError, .protectionFailed("mock protection error"))
        XCTAssertTrue(fm.fileExists(atPath: legacy.path))
        XCTAssertFalse(fm.fileExists(atPath: target.path))

        let writeTarget = tempDir.appendingPathComponent("write-prot/Kairo-trace.log")
        let writeOK = CrashTrace.writeLine(
            "should-fail-protection",
            to: writeTarget,
            attributeApplier: { _ in throw CrashTrace.LogError.backupExclusionFailed("mock backup flag error") }
        )
        XCTAssertFalse(writeOK)
        XCTAssertEqual(CrashTrace.lastError, .backupExclusionFailed("mock backup flag error"))
    }

    func testFileAndDirectoryProtectionAttributesPersistAcrossRepeatedCalls() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let configDir = base.appendingPathComponent("Kairo", isDirectory: true)
        let logDir = configDir.appendingPathComponent("Logs", isDirectory: true)
        defer { try? fm.removeItem(at: base) }

        try SecureFileStore.ensureProtectedDirectory(configDir)
        try SecureFileStore.ensureProtectedDirectory(configDir)
        let dirValues = try configDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)

        let configFile = configDir.appendingPathComponent("spaces.json")
        let keyProvider = MockKeychainProvider(status: errSecSuccess, key: Data(repeating: 0x71, count: 32))
        try SecureFileStore.write(Data("[]".utf8), to: configFile, keyProvider: keyProvider)
        let fileValues = try configFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)

        let logFile = logDir.appendingPathComponent("Kairo-trace.log")
        CrashTrace.writeLine("protection-check", to: logFile)
        let logDirValues = try logDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let logFileValues = try logFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(logDirValues.isExcludedFromBackup, true)
        XCTAssertEqual(logFileValues.isExcludedFromBackup, true)

        #if os(iOS) && !targetEnvironment(simulator)
        let dirProt = (try fm.attributesOfItem(atPath: configDir.path))[.protectionKey] as? FileProtectionType
        let fileProt = (try fm.attributesOfItem(atPath: configFile.path))[.protectionKey] as? FileProtectionType
        let logDirProt = (try fm.attributesOfItem(atPath: logDir.path))[.protectionKey] as? FileProtectionType
        let logFileProt = (try fm.attributesOfItem(atPath: logFile.path))[.protectionKey] as? FileProtectionType
        XCTAssertEqual(dirProt, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(fileProt, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(logDirProt, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(logFileProt, .completeUntilFirstUserAuthentication)
        #endif
    }
}


@MainActor
final class KairoP1CoreIsolationTests: XCTestCase {
    func testCoreManagerStopAndActiveNodeCheckRespectsEndpointSignature() {
        let nodeA = ProxyNode(
            id: UUID(), label: "Shared-Label", kind: .local, proto: "vless",
            host: "a.example.com", port: 443, password: "pw-a",
            tls: true, country: "US", needsCore: true
        )
        let nodeB = ProxyNode(
            id: UUID(), label: "Shared-Label", kind: .local, proto: "vless",
            host: "b.example.com", port: 443, password: "pw-b",
            tls: true, country: "US", needsCore: true
        )
        XCTAssertNotEqual(nodeA.endpointSignature, nodeB.endpointSignature)
        XCTAssertFalse(CoreManager.shared.isCoreActive(spaceID: UUID(), node: nodeA))
    }

    func testSpaceSwitchPreservesIsolatedStoresAndDeleteDoesNotAffectOtherSpace() async throws {
        let store = SpaceStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("p1_iso_\(UUID().uuidString).json"),
            writeHandler: { _, _ in },
            readHandler: { _ in nil }
        )
        store.createSpace(name: "P1-A", emoji: "🅰️", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        store.createSpace(name: "P1-B", emoji: "🅱️", fingerprint: .defaultEnglish(), proxy: .none, ai: .chatgpt)
        let spaceA = store.spaces[0]
        let spaceB = store.spaces[1]

        let dsA = WKWebsiteDataStore(forIdentifier: spaceA.dataStoreID)
        let dsB = WKWebsiteDataStore(forIdentifier: spaceB.dataStoreID)
        defer {
            dsA.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
            dsB.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }

        let cookieA = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "muse.ai", .path: "/", .name: "a_tok", .value: "val_a", .secure: "TRUE"
        ]))
        let cookieB = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "chatgpt.com", .path: "/", .name: "b_tok", .value: "val_b", .secure: "TRUE"
        ]))
        await dsA.httpCookieStore.setCookie(cookieA)
        await dsB.httpCookieStore.setCookie(cookieB)

        let preCookiesA = await dsA.httpCookieStore.allCookies()
        let preCookiesB = await dsB.httpCookieStore.allCookies()
        XCTAssertTrue(preCookiesA.contains(where: { $0.name == "a_tok" && $0.value == "val_a" }))
        XCTAssertFalse(preCookiesA.contains(where: { $0.name == "b_tok" }))
        XCTAssertTrue(preCookiesB.contains(where: { $0.name == "b_tok" && $0.value == "val_b" }))
        XCTAssertFalse(preCookiesB.contains(where: { $0.name == "a_tok" }))

        store.switchTo(spaceA)
        XCTAssertEqual(store.activeSpaceID, spaceA.id)
        try store.deleteSpaceOrThrow(spaceB)
        XCTAssertEqual(store.spaces.map(\.id), [spaceA.id])

        let cookiesA = await dsA.httpCookieStore.allCookies()
        XCTAssertTrue(cookiesA.contains(where: { $0.name == "a_tok" && $0.value == "val_a" }))
        XCTAssertFalse(cookiesA.contains(where: { $0.name == "b_tok" }))
    }


    func testCoreManagerReloadFailureSetsFailedStateAndStopResetsKeepAlive() async {
        let space = Space(name: "CoreFail", emoji: "💥", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        let badNode = ProxyNode(
            id: UUID(), label: "BadProto", kind: .local, proto: "unsupported_proto",
            host: "bad.example.com", port: 443, password: "pw",
            tls: true, country: "US", needsCore: true
        )
        let genBefore = CoreManager.shared.keepAliveGeneration
        do {
            try await CoreManager.shared.startCore(for: space, node: badNode)
            XCTFail("Expected startCore to fail on unsupported protocol")
        } catch {
            if case .failed = CoreManager.shared.state {
                // expected
            } else {
                XCTFail("Expected CoreState.failed, got \(CoreManager.shared.state)")
            }
            XCTAssertNotNil(CoreManager.shared.lastError)
            XCTAssertNil(CoreManager.shared.activeNodeSnapshot())
            XCTAssertFalse(CoreManager.shared.isCoreActive(spaceID: space.id, node: badNode))
        }

        CoreManager.shared.stopSpaceCore()
        XCTAssertEqual(CoreManager.shared.state, .stopped)
        XCTAssertGreaterThan(CoreManager.shared.keepAliveGeneration, genBefore)
    }

    func testWebViewFactoryVerifyBindingRejectsMismatchedSpaceID() {
        let space = Space(name: "BindCheck", emoji: "🔒", fingerprint: .defaultEnglish(), proxy: .none, ai: .muse)
        let webView = WebViewFactory.makeWebView(for: space)
        XCTAssertTrue(WebViewFactory.verifyBinding(webView, expected: space.dataStoreID))
        XCTAssertFalse(WebViewFactory.verifyBinding(webView, expected: UUID()))
    }
}


@MainActor
final class KairoP2NetworkSecurityTests: XCTestCase {
    func testProxyConfigurationsDisableFailoverAndRejectInvalidPorts() throws {
        XCTAssertThrowsError(try ProxyManager.proxyConfigurations(for: .none))
        XCTAssertThrowsError(try ProxyManager.proxyConfigurations(for: ProxyConfig(kind: .http, host: "127.0.0.1", port: 0)))
        XCTAssertThrowsError(try ProxyManager.proxyConfigurations(for: ProxyConfig(kind: .socks5, host: "127.0.0.1", port: 65536)))

        let localConfigs = try ProxyManager.proxyConfigurations(for: ProxyConfig(kind: .local, localPort: CoreManager.spacePort))
        XCTAssertEqual(localConfigs.count, 1)
        XCTAssertFalse(localConfigs[0].allowFailover)

        let httpConfigs = try ProxyManager.proxyConfigurations(for: ProxyConfig(kind: .http, host: "127.0.0.1", port: 8080))
        XCTAssertEqual(httpConfigs.count, 1)
        XCTAssertFalse(httpConfigs[0].allowFailover)

        let socksConfigs = try ProxyManager.proxyConfigurations(for: ProxyConfig(kind: .socks5, host: "127.0.0.1", port: 1080))
        XCTAssertEqual(socksConfigs.count, 1)
        XCTAssertFalse(socksConfigs[0].allowFailover)
    }

    func testSpeedTesterHttpLatencyRejectsEmptyProxyConfigsFailClosed() async {
        let ms = await SpeedTester.httpLatency(proxyConfigs: [], timeout: 1)
        XCTAssertNil(ms)
    }

    func testSingBoxConfigUsesProxyDNSForBrowsingAndProxyAsFinalOutbound() throws {
        let node = ProxyNode(
            id: UUID(), label: "P2-DNS", kind: .local, proto: "trojan",
            host: "dns-check.example.com", port: 443, password: "pw",
            tls: true, country: "US", needsCore: true
        )
        let browsingJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort, forSpeedTest: false)
        let browsingObj = try XCTSerializationHelper.jsonDict(browsingJSON)
        let dns = browsingObj["dns"] as? [String: Any]
        let route = browsingObj["route"] as? [String: Any]
        XCTAssertEqual(dns?["final"] as? String, "proxy-dns")
        XCTAssertEqual(route?["final"] as? String, "proxy")
        let servers = dns?["servers"] as? [[String: Any]] ?? []
        let proxyDNS = servers.first(where: { ($0["tag"] as? String) == "proxy-dns" })
        let proxyDNSBak = servers.first(where: { ($0["tag"] as? String) == "proxy-dns-bak" })
        XCTAssertEqual(proxyDNS?["type"] as? String, "https")
        XCTAssertEqual(proxyDNS?["server"] as? String, "1.1.1.1")
        XCTAssertEqual(proxyDNS?["detour"] as? String, "proxy")
        XCTAssertEqual(proxyDNSBak?["type"] as? String, "https")
        XCTAssertEqual(proxyDNSBak?["server"] as? String, "1.0.0.1")
        XCTAssertEqual(proxyDNSBak?["detour"] as? String, "proxy")
    }

    func testHealthCheckFailureFailsClosedOnUnreachableOrNoneProxy() async {
        let noneFailure = await ProxyManager.healthCheckFailure(proxy: .none, urlString: "https://muse.ai/")
        XCTAssertNotNil(noneFailure)

        let deadProxy = ProxyConfig(kind: .http, host: "127.0.0.1", port: 59994)
        let deadFailure = await ProxyManager.healthCheckFailure(proxy: deadProxy, urlString: "https://muse.ai/")
        XCTAssertNotNil(deadFailure)
    }

    func testSubscriptionRedirectGuardAllowsSameHTTPSHostAndPort() {
        let guardObj = SubscriptionRedirectGuard(allowedHost: "sub.example.com", allowedPort: nil, maximumBytes: 1024)
        let req = URLRequest(url: URL(string: "https://sub.example.com/v2/list")!)
        XCTAssertNotNil(guardObj.validateRedirectRequest(req))
        XCTAssertFalse(guardObj.didRejectRedirect)
    }

    func testSubscriptionRedirectGuardRejectsDifferentHost() {
        let guardObj = SubscriptionRedirectGuard(allowedHost: "sub.example.com", allowedPort: nil, maximumBytes: 1024)
        let req = URLRequest(url: URL(string: "https://evil.example.net/v2/list")!)
        XCTAssertNil(guardObj.validateRedirectRequest(req))
        XCTAssertTrue(guardObj.didRejectRedirect)
    }

    func testSubscriptionRedirectGuardRejectsDifferentPort() {
        let guardObj = SubscriptionRedirectGuard(allowedHost: "sub.example.com", allowedPort: 8443, maximumBytes: 1024)
        let req = URLRequest(url: URL(string: "https://sub.example.com:9443/v2/list")!)
        XCTAssertNil(guardObj.validateRedirectRequest(req))
        XCTAssertTrue(guardObj.didRejectRedirect)
    }

    func testSubscriptionRedirectGuardRejectsHTTPDowngrade() {
        let guardObj = SubscriptionRedirectGuard(allowedHost: "sub.example.com", allowedPort: nil, maximumBytes: 1024)
        let req = URLRequest(url: URL(string: "http://sub.example.com/v2/list")!)
        XCTAssertNil(guardObj.validateRedirectRequest(req))
        XCTAssertTrue(guardObj.didRejectRedirect)
    }

    func testSubscriptionRedirectGuardRejectsEmbeddedCredentials() {
        let guardObj = SubscriptionRedirectGuard(allowedHost: "sub.example.com", allowedPort: nil, maximumBytes: 1024)
        let req = URLRequest(url: URL(string: "https://user:secret@sub.example.com/v2/list")!)
        XCTAssertNil(guardObj.validateRedirectRequest(req))
        XCTAssertTrue(guardObj.didRejectRedirect)
    }
}


@MainActor
final class KairoP3FingerprintTests: XCTestCase {
    func testFingerprintScriptRemovesDOMRectPerturbationAndDefaultsCanvasFarblingOff() {
        let space = Space(name: "FP2", emoji: "🧬")
        XCTAssertFalse(space.canvasFarbling)

        let scriptDefault = FingerprintScript.source(for: space.fingerprint, seed: 0)
        XCTAssertFalse(scriptDefault.contains("getBoundingClientRect"))
        XCTAssertFalse(scriptDefault.contains("getClientRects"))

        let scriptSeeded = FingerprintScript.source(for: space.fingerprint, seed: space.identitySeed)
        XCTAssertFalse(scriptSeeded.contains("getBoundingClientRect"))
        XCTAssertFalse(scriptSeeded.contains("getClientRects"))
        XCTAssertTrue(scriptSeeded.contains("getImageData"))
    }

    func testDefaultUserAgentUsesStandardizedWKWebViewTemplateWithoutDeviceProbing() {
        XCTAssertEqual(UserAgentTemplatePolicy.defaultKind, .wkWebView)
        let def = FingerprintProfile.defaultEnglish()
        XCTAssertEqual(def.userAgentKind, .wkWebView)
        XCTAssertEqual(def.userAgent, UserAgentTemplatePolicy.standardizedWKWebViewTemplate)
        XCTAssertFalse(def.userAgent.contains("Version/"))
        XCTAssertFalse(def.userAgent.contains("Safari/"))
        XCTAssertEqual(def.platform, "iPhone")
        XCTAssertEqual(def.language, "en-US")
    }

    func testSafariAndWKWebViewModesAreDistinctAndDoNotDeriveSafariVersionFromIOSVersion() {
        let wkUA = UserAgentTemplatePolicy.userAgent(for: .wkWebView)
        let safariUA = UserAgentTemplatePolicy.userAgent(for: .safari)
        XCTAssertNotEqual(wkUA, safariUA)
        XCTAssertFalse(wkUA.contains("Version/"))
        XCTAssertFalse(wkUA.contains("Safari/"))
        XCTAssertTrue(safariUA.contains("CPU iPhone OS 18_7 like Mac OS X"))
        XCTAssertTrue(safariUA.contains("Version/18.6"))
        XCTAssertFalse(safariUA.contains("Version/18.7"))
        XCTAssertTrue(safariUA.contains("Safari/604.1"))
    }

    func testFirstSpaceCreationAndRegionSwitchWorkSynchronouslyWithoutProbingOrUnsupportedRegions() {
        let firstUS = FingerprintProfile.random(region: .us, screenSize: (393, 852))
        let switchedJP = FingerprintProfile.random(region: .jp, screenSize: (393, 852))
        XCTAssertEqual(firstUS.timeZoneID, "America/New_York")
        XCTAssertEqual(switchedJP.timeZoneID, "Asia/Tokyo")
        XCTAssertEqual(firstUS.userAgent, switchedJP.userAgent)
        XCTAssertTrue(AIRegionPolicy.isSupportedFingerprint(timeZoneID: firstUS.timeZoneID, locale: firstUS.locale, language: firstUS.language))
        XCTAssertTrue(AIRegionPolicy.isSupportedFingerprint(timeZoneID: switchedJP.timeZoneID, locale: switchedJP.locale, language: switchedJP.language))

        // 即使外部传入不支持的语言或地区，也不会生成 zh-CN 或受限地区默认配置
        let guarded = FingerprintProfile.defaultEnglish(locale: "zh-CN", language: "zh-CN", timeZoneID: "Asia/Shanghai")
        XCTAssertEqual(guarded.locale, "en-US")
        XCTAssertEqual(guarded.language, "en-US")
        XCTAssertEqual(guarded.timeZoneID, "America/New_York")
    }

    func testMultiSpaceUserAgentIsolationAndManualUAStickinessAcrossRestart() throws {
        var spaceA = Space(name: "SpaceA", emoji: "🅰️", fingerprint: FingerprintProfile.defaultEnglish(userAgentKind: .wkWebView), proxy: .none)
        var spaceB = Space(name: "SpaceB", emoji: "🅱️", fingerprint: FingerprintProfile.defaultEnglish(userAgentKind: .safari), proxy: .none)
        let customUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CustomKairo/1.0"
        spaceB.fingerprint.userAgent = customUA

        let encoded = try JSONEncoder().encode([spaceA, spaceB])
        let decoded = try JSONDecoder().decode([Space].self, from: encoded)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].fingerprint.userAgent, UserAgentTemplatePolicy.standardizedWKWebViewTemplate)
        XCTAssertEqual(decoded[0].fingerprint.userAgentKind, .wkWebView)
        XCTAssertEqual(decoded[1].fingerprint.userAgent, customUA)
        XCTAssertEqual(decoded[1].fingerprint.userAgentKind, .safari)
    }

    func testLegacyCodableFingerprintWithoutUserAgentKindDecodesSafely() throws {
        let legacyJSON = """
        {
          "locale": "en-US",
          "language": "en-US",
          "timeZoneID": "America/New_York",
          "userAgent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1",
          "platform": "iPhone",
          "screenWidth": 393,
          "screenHeight": 852,
          "devicePixelRatio": 3.0,
          "webGLVendor": "Apple Inc.",
          "webGLRenderer": "Apple GPU",
          "hardwareConcurrency": 6,
          "deviceMemoryGB": 8,
          "webRTCBlocked": true
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(FingerprintProfile.self, from: legacyJSON)
        XCTAssertEqual(decoded.userAgentKind, .safari)
        XCTAssertEqual(decoded.timeZoneID, "America/New_York")
        XCTAssertEqual(decoded.locale, "en-US")
    }

    func testFingerprintAuditCompareDetectsWebRTCGPCAndUserAgentKindMismatches() {
        let profile = FingerprintProfile.defaultEnglish(userAgentKind: .wkWebView)
        let safariMismatchedUA = UserAgentTemplatePolicy.userAgent(for: .safari)
        let json = """
        {
          "userAgent": "\(safariMismatchedUA)",
          "platform": "iPhone",
          "language": "en-US",
          "timeZone": "America/New_York",
          "screenWidth": 393,
          "screenHeight": 852,
          "colorDepth": 24,
          "hardwareConcurrency": 6,
          "maxTouchPoints": 5,
          "webGLVendor": "Apple Inc.",
          "webGLRenderer": "Apple GPU",
          "protoThrows": true,
          "dtfOk": true,
          "webrtc": "function",
          "webtransport": "undefined",
          "battery": "undefined",
          "globalPrivacyControl": false
        }
        """
        let mismatches = FingerprintAudit.compare(jsonString: json, expected: profile)
        XCTAssertTrue(mismatches.contains(where: { $0.field == "RTCPeerConnection" }))
        XCTAssertTrue(mismatches.contains(where: { $0.field == "globalPrivacyControl" }))
        XCTAssertTrue(mismatches.contains(where: { $0.field == "userAgentKind" }))
    }
}


@MainActor
final class KairoP4SentinelTests: XCTestCase {
    func testExternalVPNDiagnosticEventClassificationRespectsActualState() {
        let notDetectedDetail = "\(ProxyManager.ExternalVPNState.notDetected.rawValue) | en0"
        XCTAssertEqual(
            SentinelCenter.classifyDiagnosticEvent(stage: "external_vpn_edge_check", detail: notDetectedDetail),
            .healthy
        )

        let suspectedDetail = "\(ProxyManager.ExternalVPNState.suspected.rawValue) | utun3"
        XCTAssertEqual(
            SentinelCenter.classifyDiagnosticEvent(stage: "external_vpn_edge_check", detail: suspectedDetail),
            .warning
        )

        let unknownDetail = "\(ProxyManager.ExternalVPNState.unknown.rawValue) | "
        XCTAssertEqual(
            SentinelCenter.classifyDiagnosticEvent(stage: "external_vpn_edge_check", detail: unknownDetail),
            .unknown
        )
    }

    func testSentinelRemoteProxyPortUsesProbeInsteadOfAssumingReachable() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SpaceStore(spacesFileURL: tempDir.appendingPathComponent("spaces.json"))
        let subStore = SubscriptionStore(fileURL: tempDir.appendingPathComponent("subs.json"))
        let remoteSpace = Space(
            name: "RemoteHTTP", emoji: "🌐",
            proxy: ProxyConfig(kind: .http, host: "198.51.100.10", port: 8080, country: "US")
        )
        store.spaces = [remoteSpace]
        store.activeSpaceID = remoteSpace.id

        let ds = WKWebsiteDataStore(forIdentifier: remoteSpace.dataStoreID)
        ds.proxyConfigurations = try ProxyManager.proxyConfigurations(for: remoteSpace.proxy)

        let unreachableSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log"),
            remotePortProbe: { _, _ in false }
        )
        XCTAssertEqual(unreachableSnapshot.spaceSummaries.first?.portStatus, .error)

        let unknownSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log"),
            remotePortProbe: { _, _ in nil }
        )
        XCTAssertEqual(unknownSnapshot.spaceSummaries.first?.portStatus, .unknown)

        let reachableSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log"),
            remotePortProbe: { _, _ in true }
        )
        XCTAssertEqual(reachableSnapshot.spaceSummaries.first?.portStatus, .healthy)
    }

    func testProxyConfigurationsVerificationPublicAPIBoundariesAndUnconfirmedSameHostPortTypes() throws {
        let httpProxy = ProxyConfig(kind: .http, host: "198.51.100.40", port: 8080, country: "US")
        let socksProxy = ProxyConfig(kind: .socks5, host: "198.51.100.40", port: 8080, country: "US")
        let httpConfigs = try ProxyManager.proxyConfigurations(for: httpProxy)
        let socksConfigs = try ProxyManager.proxyConfigurations(for: socksProxy)

        // 1. 公开字段均匹配时返回 .unconfirmed，绝不伪造 .verified
        if case .unconfirmed = ProxyManager.verifyProxyConfigurations(actual: httpConfigs, expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .unconfirmed for identical public ProxyConfiguration fields")
        }

        // 2. 同主机同端口但 HTTP vs SOCKS5 类型不同：因公开 API 无法读取协议类型且 debugDescription 不得单独决定 .mismatch，返回 .unconfirmed
        if case .unconfirmed = ProxyManager.verifyProxyConfigurations(actual: socksConfigs, expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .unconfirmed when only non-public type differs and debugDescription is non-authoritative")
        }

        // 3. allowFailover 不一致 -> .mismatch
        var failoverConfig = httpConfigs[0]
        failoverConfig.allowFailover = true
        if case .mismatch = ProxyManager.verifyProxyConfigurations(actual: [failoverConfig], expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .mismatch when allowFailover is true")
        }

        // 4. matchDomains 不一致 -> .mismatch
        var scopedConfig = httpConfigs[0]
        scopedConfig.matchDomains = ["example.com"]
        if case .mismatch = ProxyManager.verifyProxyConfigurations(actual: [scopedConfig], expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .mismatch when matchDomains differs")
        }

        // 5. excludedDomains 不一致 -> .mismatch
        var excludedConfig = httpConfigs[0]
        excludedConfig.excludedDomains = ["internal.local"]
        if case .mismatch = ProxyManager.verifyProxyConfigurations(actual: [excludedConfig], expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .mismatch when excludedDomains differs")
        }

        // 6. 配置数量不一致 -> .mismatch
        if case .mismatch = ProxyManager.verifyProxyConfigurations(actual: httpConfigs + httpConfigs, expected: httpConfigs, proxy: httpProxy) {
        } else {
            XCTFail("Expected .mismatch when configuration count differs")
        }
    }

    func testSentinelCenterAndDiagnoseLayeredHealthMapBindingResultsConsistently() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-wk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SpaceStore(spacesFileURL: tempDir.appendingPathComponent("spaces.json"))
        let subStore = SubscriptionStore(fileURL: tempDir.appendingPathComponent("subs.json"))

        var uninitializedInactive = Space(
            name: "ColdSpace", emoji: "🧊",
            proxy: ProxyConfig(kind: .http, host: "198.51.100.20", port: 8080, country: "US")
        )
        uninitializedInactive.lastUsedAt = nil
        uninitializedInactive.pinnedExitIP = nil
        uninitializedInactive.lastAppliedNode = nil

        var boundSpace = Space(
            name: "BoundSpace", emoji: "🛡️",
            proxy: ProxyConfig(kind: .http, host: "198.51.100.25", port: 8080, country: "US")
        )
        boundSpace.lastUsedAt = Date()

        var failoverMismatchSpace = Space(
            name: "FailoverSpace", emoji: "⚠️",
            proxy: ProxyConfig(kind: .http, host: "198.51.100.30", port: 8080, country: "US")
        )
        failoverMismatchSpace.lastUsedAt = Date()

        let dsCold = WKWebsiteDataStore(forIdentifier: uninitializedInactive.dataStoreID)
        dsCold.proxyConfigurations = []

        let dsBound = WKWebsiteDataStore(forIdentifier: boundSpace.dataStoreID)
        dsBound.proxyConfigurations = try ProxyManager.proxyConfigurations(for: boundSpace.proxy)

        let dsFailover = WKWebsiteDataStore(forIdentifier: failoverMismatchSpace.dataStoreID)
        var badFailover = try ProxyManager.proxyConfigurations(for: failoverMismatchSpace.proxy)
        badFailover[0].allowFailover = true
        dsFailover.proxyConfigurations = badFailover

        store.spaces = [uninitializedInactive, boundSpace, failoverMismatchSpace]
        store.activeSpaceID = boundSpace.id

        let snapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log"),
            remotePortProbe: { _, _ in true }
        )

        let coldSummary = snapshot.spaceSummaries.first(where: { $0.id == uninitializedInactive.id })
        let boundSummary = snapshot.spaceSummaries.first(where: { $0.id == boundSpace.id })
        let mismatchSummary = snapshot.spaceSummaries.first(where: { $0.id == failoverMismatchSpace.id })
        XCTAssertEqual(coldSummary?.webKitBoundStatus, .unknown)
        XCTAssertEqual(coldSummary?.webKitBindingLabel, "未初始化（冷空间）")

        var usedInactive = Space(
            name: "UsedInactive", emoji: "🌙",
            proxy: ProxyConfig(kind: .http, host: "198.51.100.22", port: 8080, country: "US")
        )
        usedInactive.lastUsedAt = Date()
        let dsUsedInactive = WKWebsiteDataStore(forIdentifier: usedInactive.dataStoreID)
        dsUsedInactive.proxyConfigurations = []
        store.spaces.append(usedInactive)
        let snapshot2 = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log"),
            remotePortProbe: { _, _ in true }
        )
        let usedInactiveSummary = snapshot2.spaceSummaries.first(where: { $0.id == usedInactive.id })
        XCTAssertEqual(usedInactiveSummary?.webKitBoundStatus, .unknown)
        XCTAssertEqual(usedInactiveSummary?.webKitBindingLabel, "未在当前会话激活")
        XCTAssertEqual(boundSummary?.webKitBoundStatus, .unknown)
        XCTAssertEqual(boundSummary?.webKitBindingLabel, "已配置（系统 API 无法确认）")
        XCTAssertEqual(mismatchSummary?.webKitBoundStatus, .error)
        XCTAssertEqual(mismatchSummary?.webKitBindingLabel, "检测到配置不匹配")

        let layeredBound = await ProxyManager.diagnoseLayeredHealth(
            for: boundSpace, dataStore: dsBound, coreAlive: true, coreError: nil, networkChanged: false
        )
        XCTAssertEqual(layeredBound.webKitBound.status, .unknown)

        let layeredFailover = await ProxyManager.diagnoseLayeredHealth(
            for: failoverMismatchSpace, dataStore: dsFailover, coreAlive: true, coreError: nil, networkChanged: false
        )
        XCTAssertEqual(layeredFailover.webKitBound.status, .error)
    }

    func testSentinelStorageCheckVerifiesRealDecryptionBeyondMagicHeader() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let spacesURL = tempDir.appendingPathComponent("spaces.json")
        let subsURL = tempDir.appendingPathComponent("subs.json")
        var forged = Data("KENCv1".utf8)
        forged.append(Data(repeating: 0xAB, count: 32))
        try forged.write(to: spacesURL)

        let store = SpaceStore(spacesFileURL: spacesURL)
        let subStore = SubscriptionStore(fileURL: subsURL)

        let corruptSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: spacesURL,
            subscriptionsURL: subsURL,
            logURL: tempDir.appendingPathComponent("trace.log"),
            spaceReadHandler: { _ in throw SecureFileStore.StoreError.corruptData }
        )
        XCTAssertEqual(corruptSnapshot.storageCheck.status, .error)

        let keychainUnavailableSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: spacesURL,
            subscriptionsURL: subsURL,
            logURL: tempDir.appendingPathComponent("trace.log"),
            spaceReadHandler: { _ in throw SecureFileStore.StoreError.keychainUnavailable(-25308) }
        )
        XCTAssertEqual(keychainUnavailableSnapshot.storageCheck.status, .unknown)

        let validSnapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: spacesURL,
            subscriptionsURL: subsURL,
            logURL: tempDir.appendingPathComponent("trace.log"),
            spaceReadHandler: { _ in [] }
        )
        XCTAssertEqual(validSnapshot.storageCheck.status, .healthy)
    }

    func testSentinelEventAggregationDeduplicatesAndExcludesNotDetectedVPN() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-ev-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SpaceStore(spacesFileURL: tempDir.appendingPathComponent("spaces.json"))
        let subStore = SubscriptionStore(fileURL: tempDir.appendingPathComponent("subs.json"))
        SwitchDiagnostics.shared.logEvent(
            spaceID: nil,
            stage: "external_vpn_edge_check",
            detail: "\(ProxyManager.ExternalVPNState.notDetected.rawValue) | en0"
        )

        let snapshot = await SentinelCenter.shared.runLocalAudit(
            store: store,
            subscriptionStore: subStore,
            spacesURL: tempDir.appendingPathComponent("spaces.json"),
            subscriptionsURL: tempDir.appendingPathComponent("subs.json"),
            logURL: tempDir.appendingPathComponent("trace.log")
        )
        let falseVPNAlarms = snapshot.recentEvents.filter {
            $0.category == "external_vpn_edge_check" && $0.summary.contains(ProxyManager.ExternalVPNState.notDetected.rawValue)
        }
        XCTAssertTrue(falseVPNAlarms.isEmpty)
        XCTAssertLessThanOrEqual(snapshot.recentEvents.count, 20)
        let uniqueIDs = Set(snapshot.recentEvents.map(\.id))
        XCTAssertEqual(uniqueIDs.count, snapshot.recentEvents.count)
    }

    // MARK: - 第二批审计修复回归测试

    func testSingBoxConfigFallsBackToHostWhenSNIIsEmptyString() throws {
        let trojan = ProxyNode(
            id: UUID(), label: "US-Trojan-EmptySNI", kind: .local, proto: "trojan",
            host: "trojan.example.com", port: 443, password: "secret",
            tls: true, country: "US", needsCore: true, sni: ""
        )
        let trojanObj = try XCTSerializationHelper.jsonDict(try SingBoxConfig.build(node: trojan, localPort: CoreManager.spacePort))
        let trojanOut = try XCTUnwrap((trojanObj["outbounds"] as? [[String: Any]])?.first(where: { $0["tag"] as? String == "proxy" }))
        let trojanTLS = try XCTUnwrap(trojanOut["tls"] as? [String: Any])
        XCTAssertEqual(trojanTLS["server_name"] as? String, "trojan.example.com")

        let anytls = ProxyNode(
            id: UUID(), label: "US-AnyTLS-EmptySNI", kind: .local, proto: "anytls",
            host: "anytls.example.com", port: 443, password: "secret",
            tls: true, country: "US", needsCore: true, sni: "   "
        )
        let anytlsObj = try XCTSerializationHelper.jsonDict(try SingBoxConfig.build(node: anytls, localPort: CoreManager.spacePort))
        let anytlsOut = try XCTUnwrap((anytlsObj["outbounds"] as? [[String: Any]])?.first(where: { $0["tag"] as? String == "proxy" }))
        let anytlsTLS = try XCTUnwrap(anytlsOut["tls"] as? [String: Any])
        XCTAssertEqual(anytlsTLS["server_name"] as? String, "anytls.example.com")

        let vless = ProxyNode(
            id: UUID(), label: "US-VLESS-EmptySNI", kind: .local, proto: "vless",
            host: "vless.example.com", port: 443, uuid: "11111111-1111-1111-1111-111111111111",
            tls: true, country: "US", needsCore: true, sni: ""
        )
        let vlessObj = try XCTSerializationHelper.jsonDict(try SingBoxConfig.build(node: vless, localPort: CoreManager.spacePort))
        let vlessOut = try XCTUnwrap((vlessObj["outbounds"] as? [[String: Any]])?.first(where: { $0["tag"] as? String == "proxy" }))
        let vlessTLS = try XCTUnwrap(vlessOut["tls"] as? [String: Any])
        XCTAssertEqual(vlessTLS["server_name"] as? String, "vless.example.com")
    }

    func testSubscriptionParserRejectsInvalidPortsEmptyHostsAndMissingCredentials() throws {
        // 1. URI 链接：端口越界、空 UUID、空密码均应被跳过
        let rawLinks = [
            "vless://@us.example.com:443?security=tls#EmptyUUID",
            "vless://11111111-1111-1111-1111-111111111111@us.example.com:70000?security=tls#BadPort",
            "trojan://@us.example.com:443#EmptyTrojanPass",
            "anytls://@us.example.com:443#EmptyAnyTLSPass",
            "trojan://validpass@us.example.com:443?sni=us.example.com#ValidTrojan",
        ].joined(separator: "\n")
        let linkResult = try SubscriptionParser.parse(Data(rawLinks.utf8))
        XCTAssertEqual(linkResult.nodes.map(\.label), ["ValidTrojan"])
        XCTAssertEqual(linkResult.skipped.count, 4)

        // 2. Clash YAML：端口 0、缺少 uuid/password 均应进入 skipped
        let clashYAML = """
        proxies:
          - name: BadPort
            type: trojan
            server: us1.example.com
            port: 0
            password: secret
          - name: MissingUUID
            type: vless
            server: us2.example.com
            port: 443
          - name: MissingPassword
            type: anytls
            server: us3.example.com
            port: 443
          - name: ValidNode
            type: trojan
            server: us4.example.com
            port: 443
            password: secret
        """
        let clashResult = SubscriptionParser.parseClashYAML(clashYAML)
        XCTAssertEqual(clashResult.nodes.map(\.label), ["ValidNode"])
        XCTAssertEqual(clashResult.skipped.count, 3)

        // 3. sing-box JSON：端口越界与缺少凭据均应进入 skipped
        let singBoxJSON = """
        {
          "outbounds": [
            { "type": "vless", "tag": "BadPort", "server": "us.example.com", "server_port": 65536, "uuid": "11111111-1111-1111-1111-111111111111" },
            { "type": "trojan", "tag": "NoPass", "server": "us.example.com", "server_port": 443, "password": "" },
            { "type": "trojan", "tag": "Good", "server": "us.example.com", "server_port": 443, "password": "secret" }
          ]
        }
        """
        let sbResult = try SubscriptionParser.parseSingBox(Data(singBoxJSON.utf8))
        XCTAssertEqual(sbResult.nodes.map(\.label), ["Good"])
        XCTAssertEqual(sbResult.skipped.count, 2)
    }

    func testSpaceBackupDecodeRejectsUnsupportedSchemaDangerousURLAndRestrictedRegion() throws {
        let validSpace = Space(name: "Valid US", emoji: "🛡️", fingerprint: .defaultEnglish(), ai: .chatgpt)
        let validData = try SpaceBackupService.exportJSON(spaces: [validSpace], appVersion: "0.7.9")
        let validObj = try XCTSerializationHelper.jsonDict(String(decoding: validData, as: UTF8.self))

        // 1. 不支持的 schemaVersion
        var badVersion = validObj
        badVersion["schemaVersion"] = 99
        let badVersionData = try JSONSerialization.data(withJSONObject: badVersion)
        XCTAssertThrowsError(try SpaceBackupService.decodeSpaces(from: badVersionData))

        // 2. 注入 javascript: 危险首页 URL
        var badURLObj = validObj
        var spacesArr = try XCTUnwrap(badURLObj["spaces"] as? [[String: Any]])
        spacesArr[0]["homepageURL"] = "javascript:alert(1)"
        badURLObj["spaces"] = spacesArr
        let badURLData = try JSONSerialization.data(withJSONObject: badURLObj)
        XCTAssertThrowsError(try SpaceBackupService.decodeSpaces(from: badURLData))

        // 3. 空白名称
        var emptyNameObj = validObj
        var emptyNameSpaces = try XCTUnwrap(emptyNameObj["spaces"] as? [[String: Any]])
        emptyNameSpaces[0]["name"] = "   "
        emptyNameObj["spaces"] = emptyNameSpaces
        let emptyNameData = try JSONSerialization.data(withJSONObject: emptyNameObj)
        XCTAssertThrowsError(try SpaceBackupService.decodeSpaces(from: emptyNameData))

        // 4. 受限地区时区
        var restrictedTZObj = validObj
        var restrictedSpaces = try XCTUnwrap(restrictedTZObj["spaces"] as? [[String: Any]])
        var fp = try XCTUnwrap(restrictedSpaces[0]["fingerprint"] as? [String: Any])
        fp["timeZoneID"] = "Asia/Shanghai"
        restrictedSpaces[0]["fingerprint"] = fp
        restrictedTZObj["spaces"] = restrictedSpaces
        let restrictedTZData = try JSONSerialization.data(withJSONObject: restrictedTZObj)
        XCTAssertThrowsError(try SpaceBackupService.decodeSpaces(from: restrictedTZData))
    }

    func testBrowserStateLoadRejectsNonHTTPSchemes() {
        let state = BrowserState()
        state.urlString = "https://muse.ai/"
        state.load(urlString: "javascript:alert(1)")
        XCTAssertEqual(state.urlString, "https://muse.ai/")
        state.load(urlString: "file:///etc/passwd")
        XCTAssertEqual(state.urlString, "https://muse.ai/")
    }

    func testCorePlatformInterfaceThreadSafeLifecycleWithoutActiveMonitor() throws {
        let platform = CorePlatformInterface()
        XCTAssertThrowsError(try platform.getInterfaces())
        XCTAssertNoThrow(try platform.closeDefaultInterfaceMonitor(nil))
        XCTAssertNoThrow(try platform.closeDefaultInterfaceMonitor(nil))
    }

    // MARK: - v0.8.0-beta 用户启动与交互路径测试

    func testAppLockStartsLockedOnColdLaunchAndUnlocksWhenDisabled() {
        let lock = AppLockController(faceIDLockEnabled: true)
        XCTAssertFalse(lock.isUnlocked)
        lock.syncLockPreference(false)
        XCTAssertTrue(lock.isUnlocked)
    }

    func testBrowserStatePrepareForSpaceSwitchResetsStagesAndURL() {
        let state = BrowserState()
        state.readyStages = SpaceReadyStages(coreReady: true, localProxyReady: true, exitVerified: true, pageReady: true, chatTransportReady: true)
        state.sessionIssue = "old issue"
        state.blockedAI = "ChatGPT"
        state.prepareForSpaceSwitch(homepageURL: "https://claude.ai/")
        XCTAssertEqual(state.readyStages, SpaceReadyStages())
        XCTAssertNil(state.sessionIssue)
        XCTAssertNil(state.blockedAI)
        XCTAssertEqual(state.urlString, "https://claude.ai/")
    }

    func testSpaceBackupDefaultVersionMatchesAppVersion() throws {
        let space = Space(name: "BetaSpace", emoji: "🚀", fingerprint: .defaultEnglish(), ai: .muse)
        let data = try SpaceBackupService.exportJSON(spaces: [space])
        let obj = try XCTSerializationHelper.jsonDict(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(obj["appVersion"] as? String, AppVersion.current)
    }

    func testAIRegionPolicyDetectsExtendedRestrictedAliasesAndAllowsUntagged() {
        XCTAssertEqual(AIRegionPolicy.inferCountry(from: "Node-zhcn-01", host: "example.com"), "CN")
        XCTAssertEqual(AIRegionPolicy.inferCountry(from: "Node-zhhk-02", host: "example.com"), "HK")
        XCTAssertEqual(AIRegionPolicy.inferCountry(from: "Node-moc-03", host: "example.com"), "MO")
        XCTAssertTrue(AIRegionPolicy.isSupported(countryCode: nil))
        XCTAssertFalse(AIRegionPolicy.isSupported(countryCode: "CN"))
        XCTAssertTrue(AIRegionPolicy.isSupported(countryCode: "HK"))
        AIRegionPolicy.setCustomAllowed("CN", allowed: true)
        XCTAssertFalse(AIRegionPolicy.isSupported(countryCode: "CN"))
        AIRegionPolicy.setCustomAllowed("MO", allowed: true)
        XCTAssertTrue(AIRegionPolicy.isSupported(countryCode: "MO"))
        AIRegionPolicy.setCustomAllowed("MO", allowed: false)
        XCTAssertFalse(AIRegionPolicy.isSupported(countryCode: "MO"))
    }

    func testSingBoxConfigRejectsPrivateIPsInBrowsingMode() throws {
        let node = ProxyNode(
            id: UUID(), label: "US-Trojan", kind: .local, proto: "trojan",
            host: "node.example.com", port: 443, password: "secret",
            tls: true, country: "US", needsCore: true
        )
        let spaceJSON = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort, forSpeedTest: false)
        let spaceObj = try XCTSerializationHelper.jsonDict(spaceJSON)
        let route = try XCTUnwrap(spaceObj["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains(where: { ($0["ip_is_private"] as? Bool) == true && ($0["action"] as? String) == "reject" }))
    }

    func testRuntimeAuditLogExportsModulesAndSanitizesSecrets() {
        let log = RuntimeAuditLog.shared
        log.resetForTesting()
        log.record(module: "SpaceProxy", status: .error, detail: "connect failed https://sub.example.com/api?token=supersecret123")

        let store = SpaceStore()
        let subStore = SubscriptionStore()
        let lock = AppLockController(faceIDLockEnabled: false)
        let bs = BrowserState()
        let report = log.exportReport(store: store, subscriptionStore: subStore, lockController: lock, browserState: bs)

        XCTAssertTrue(report.contains("=== Kairo 启动与运行参数自检日志 ==="))
        XCTAssertTrue(report.contains("[1. 模块生效与健康状态]"))
        XCTAssertTrue(report.contains("[ERR] SpaceProxy:"))
        XCTAssertFalse(report.contains("supersecret123"))
    }

    func testSingBoxConfigTwoHopDetourAndIPv6Toggle() throws {
        let exitNode = ProxyNode(
            id: UUID(), label: "US-Res", kind: .local, proto: "socks5",
            host: "res.example.com", port: 1080, username: "user-{session}", password: "pw-{rand}",
            tls: false, country: "US", needsCore: true
        )
        let transitNode = ProxyNode(
            id: UUID(), label: "HK-Transit", kind: .local, proto: "trojan",
            host: "transit.example.com", port: 443, password: "secret",
            tls: true, country: "HK", needsCore: true
        )
        let jsonStr = try SingBoxConfig.build(
            node: exitNode,
            transitNode: transitNode,
            localPort: CoreManager.spacePort,
            forSpeedTest: false,
            enableIPv6: false,
            sessionSeed: "abc12345"
        )
        let obj = try XCTSerializationHelper.jsonDict(jsonStr)
        let dns = try XCTUnwrap(obj["dns"] as? [String: Any])
        XCTAssertEqual(dns["strategy"] as? String, "ipv4_only")

        let outbounds = try XCTUnwrap(obj["outbounds"] as? [[String: Any]])
        let proxyOut = try XCTUnwrap(outbounds.first(where: { ($0["tag"] as? String) == "proxy" }))
        XCTAssertEqual(proxyOut["detour"] as? String, "transit")
        XCTAssertEqual(proxyOut["username"] as? String, "user-abc12345")
        XCTAssertEqual(proxyOut["password"] as? String, "pw-abc12345")
        XCTAssertTrue(outbounds.contains(where: { ($0["tag"] as? String) == "transit" }))
    }

    func testCookieImportServiceDomainAllowlistAndHttpOnlyParsing() throws {
        let netscape = """
        # Netscape HTTP Cookie File
        #HttpOnly_.muse.ai	TRUE	/	TRUE	1900000000	session_id	abc
        .google.com	TRUE	/	TRUE	1900000000	NID	xyz
        .chatgpt.com	TRUE	/	TRUE	1900000000	__Secure-next	def
        """
        let parsed = try CookieImportService.parseCookies(from: netscape)
        XCTAssertEqual(parsed.count, 3)
        let museOnly = CookieImportService.filterCookies(parsed, for: .muse, customHost: nil)
        XCTAssertEqual(museOnly.count, 1)
        XCTAssertEqual(museOnly.first?.name, "session_id")
        XCTAssertEqual(museOnly.first?.httpOnly, true)

        let jsonCookies = """
        [{"domain": ".muse.ai", "name": "auth_token", "value": "tok", "path": "/", "secure": true, "httpOnly": true}]
        """
        let parsedJSON = try CookieImportService.parseCookies(from: jsonCookies)
        XCTAssertEqual(parsedJSON.count, 1)
        XCTAssertTrue(parsedJSON[0].httpOnly)
        XCTAssertTrue(parsedJSON[0].secure)
    }

    func testSpaceAndProxyConfigV082CodableBackwardCompatibility() throws {
        let oldJSON = """
        {
          "kind": "http",
          "host": "1.2.3.4",
          "port": 8080,
          "username": "u-{session}",
          "password": "p-{rand}"
        }
        """
        let decoded = try JSONDecoder().decode(ProxyConfig.self, from: Data(oldJSON.utf8))
        XCTAssertNil(decoded.transitNodeLabel)
        XCTAssertNil(decoded.enableIPv6)
        var withSeed = decoded
        withSeed.sessionSeed = "seed99"
        let resolved = withSeed.resolvedForRuntime()
        XCTAssertEqual(resolved.username, "u-seed99")
        XCTAssertEqual(resolved.password, "p-seed99")
    }

    func testExitIPCollisionDetection() {
        var a = Space(name: "主号", emoji: "😀", fingerprint: .defaultEnglish(), proxy: .none)
        a.pinnedExitIP = "203.0.113.10"
        var b = Space(name: "副号", emoji: "😎", fingerprint: .defaultEnglish(), proxy: .none)
        b.pinnedExitIP = "203.0.113.10"
        var c = Space(name: "独立号", emoji: "🤖", fingerprint: .defaultEnglish(), proxy: .none)
        c.pinnedExitIP = "198.51.100.7"
        let hits = ProxyManager.detectExitIPCollisions(for: a.id, exitIP: "203.0.113.10", among: [a, b, c])
        XCTAssertEqual(hits, ["副号"])
        XCTAssertTrue(ProxyManager.detectExitIPCollisions(for: c.id, exitIP: "198.51.100.7", among: [a, b, c]).isEmpty)
    }

    func testFatalProxyErrorAndFormatting() {
        XCTAssertTrue(ProxyManager.isFatalProxyError("407 Proxy Authentication Required"))
        XCTAssertTrue(ProxyManager.isFatalProxyError("ECONNREFUSED 127.0.0.1:7890"))
        XCTAssertFalse(ProxyManager.isFatalProxyError("The request timed out."))
        XCTAssertEqual(ProxyManager.formatProbeError("407 Proxy Authentication Required"), "代理鉴权失败（407 / 账号密码无效）")
        XCTAssertEqual(ProxyManager.formatProbeError("request timed out"), "连接超时")
    }

    func testOAuthPopupHostConfinement() {
        XCTAssertTrue(MuseWebView.Coordinator.isConfinedAuthOrAIHost(URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!, currentAI: .muse, customHost: nil))
        XCTAssertTrue(MuseWebView.Coordinator.isConfinedAuthOrAIHost(URL(string: "https://auth.openai.com/login")!, currentAI: .chatgpt, customHost: nil))
        XCTAssertFalse(MuseWebView.Coordinator.isConfinedAuthOrAIHost(URL(string: "https://example.org/docs")!, currentAI: .muse, customHost: nil))
    }

    func testProxyNodeQuarantineDefaultsFalse() throws {
        let node = ProxyNode(id: UUID(), label: "US-1", kind: .local, proto: "vless", host: "1.2.3.4", port: 443, needsCore: true)
        XCTAssertFalse(node.quarantined)
        let data = try JSONEncoder().encode(node)
        var obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        obj.removeValue(forKey: "quarantined")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try JSONDecoder().decode(ProxyNode.self, from: legacyData)
        XCTAssertFalse(decoded.quarantined)
    }
}
