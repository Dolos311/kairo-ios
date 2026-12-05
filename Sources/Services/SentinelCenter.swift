import Foundation
import WebKit

/// Kairo Sentinel 纯本地安全中心：
/// 1. 聚合全局存储、Core/端口、外部 VPN 边界与全部 Space 实时状态；
/// 2. 严格区分「正常 / 告警 / 异常 / 无法检测」，绝不伪造“已通过”；
/// 3. 纯本地运行，不依赖任何远程服务。
@MainActor
final class SentinelCenter: ObservableObject {
    static let shared = SentinelCenter()

    enum CheckStatus: String, Codable, Equatable {
        case healthy = "正常"
        case warning = "告警"
        case error = "异常"
        case unknown = "无法检测"

        var rank: Int {
            switch self {
            case .healthy: return 0
            case .warning: return 1
            case .unknown: return 2
            case .error: return 3
            }
        }
    }

    struct GlobalCheckItem: Identifiable, Equatable {
        let id: String
        let title: String
        let status: CheckStatus
        let detail: String
        let checkedAt: Date
    }

    struct SpaceHealthSummary: Identifiable, Equatable {
        let id: UUID
        let name: String
        let emoji: String
        let aiLabel: String
        let isActive: Bool
        let overallStatus: CheckStatus
        let proxyKindLabel: String
        let proxyEnabled: Bool
        let webKitBoundStatus: CheckStatus
        let webKitBindingLabel: String
        let webKitBoundDetail: String
        let coreStatus: CheckStatus
        let coreDetail: String
        let portStatus: CheckStatus
        let portDetail: String
        let coherenceStatus: CheckStatus
        let coherenceDetail: String
        let pinnedExitCountry: String?
        let pinnedExitIP: String?
    }

    struct SecurityEventEntry: Identifiable, Equatable {
        let id: UUID
        let timestamp: Date
        let spaceID: UUID?
        let spaceName: String
        let severity: CheckStatus
        let category: String
        let summary: String
    }

    struct GlobalSecuritySnapshot: Equatable {
        let overallStatus: CheckStatus
        let checkedAt: Date
        let storageCheck: GlobalCheckItem
        let coreCheck: GlobalCheckItem
        let externalVPNCheck: GlobalCheckItem
        let spaceSummaries: [SpaceHealthSummary]
        let recentEvents: [SecurityEventEntry]
    }

    @Published private(set) var latestSnapshot: GlobalSecuritySnapshot?
    @Published private(set) var isAuditing = false

    private init() {}

    /// 诊断事件严重程度分类：严格解析 external_vpn_edge_check 的真实 ExternalVPNState，
    /// 未检测到外部 VPN 时返回 .healthy（绝不生成虚假告警）。
    static func classifyDiagnosticEvent(stage: String, detail: String) -> CheckStatus {
        if stage == "external_vpn_edge_check" || stage.contains("external_vpn") {
            let stateToken = detail.components(separatedBy: " | ").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? detail
            if stateToken == ProxyManager.ExternalVPNState.notDetected.rawValue {
                return .healthy
            }
            if stateToken == ProxyManager.ExternalVPNState.suspected.rawValue {
                return .warning
            }
            if stateToken == ProxyManager.ExternalVPNState.unknown.rawValue {
                return .unknown
            }
            return .unknown
        }
        if stage.contains("error") || stage.contains("fail") {
            return .error
        }
        if stage.contains("network_changed") {
            return .warning
        }
        return .healthy
    }

    @discardableResult
    func runLocalAudit(
        store: SpaceStore,
        subscriptionStore: SubscriptionStore,
        spacesURL: URL? = nil,
        subscriptionsURL: URL? = nil,
        logURL: URL? = nil,
        portProbe: ((Int) async -> Bool)? = nil,
        remotePortProbe: ((String, Int) async -> Bool?)? = nil,
        spaceReadHandler: ((URL) throws -> [Space])? = nil,
        subscriptionReadHandler: ((URL) throws -> [Subscription])? = nil,
        activeProxyProbe: (([ProxyConfiguration]) async -> Int?)? = nil
    ) async -> GlobalSecuritySnapshot {
        isAuditing = true
        defer { isAuditing = false }

        let now = Date()
        let resolvedSpacesURL = spacesURL ?? SecureFileStore.protectedConfigURL(filename: "spaces.json")
        let resolvedSubsURL = subscriptionsURL ?? SecureFileStore.protectedConfigURL(filename: "subscriptions.json")
        let resolvedLogURL = logURL ?? CrashTrace.logURL()
        let probePort: (Int) async -> Bool = portProbe ?? { port in
            await ProxyManager.probeLocalPortReachable(port: port)
        }
        let probeRemotePort: (String, Int) async -> Bool? = remotePortProbe ?? { host, port in
            let ms = await SpeedTester.tcpLatency(host: host, port: port, timeout: 2.0)
            return ms != nil
        }

        // 1. 存储与日志安全检查（同时校验 Magic Header 与真实 AES-GCM 解密 + JSON 解码）
        let storageCheck = evaluateStorage(
            store: store,
            subscriptionStore: subscriptionStore,
            spacesURL: resolvedSpacesURL,
            subscriptionsURL: resolvedSubsURL,
            logURL: resolvedLogURL,
            spaceReadHandler: spaceReadHandler ?? { url in
                guard let data = try SecureFileStore.read(from: url) else { return [] }
                return try JSONDecoder().decode([Space].self, from: data)
            },
            subscriptionReadHandler: subscriptionReadHandler ?? { url in
                guard let data = try SecureFileStore.read(from: url) else { return [] }
                return try JSONDecoder().decode([Subscription].self, from: data)
            },
            now: now
        )

        // 2. Core 与本地端口检查
        let snapshot = CoreManager.shared.activeSnapshot()
        let activeSpace = store.activeSpace
        let activeUsesLocal = (activeSpace?.proxyEnabled == true && activeSpace?.proxy.kind == .local)
        let activePortReachable: Bool?
        if snapshot.ownerID != nil || activeUsesLocal {
            activePortReachable = await probePort(snapshot.port ?? CoreManager.spacePort)
        } else {
            activePortReachable = nil
        }
        let coreCheck = evaluateCore(
            snapshot: snapshot,
            activeSpace: activeSpace,
            portReachable: activePortReachable,
            now: now
        )

        // 3. 外部 VPN / 系统代理边界检查
        let vpnReport = store.refreshExternalVPNCheck()
        let vpnStatus: CheckStatus = {
            switch vpnReport.state {
            case .notDetected: return .healthy
            case .suspected: return .warning
            case .unknown: return .unknown
            }
        }()
        let externalVPNCheck = GlobalCheckItem(
            id: "external_vpn",
            title: "外部 VPN / 系统代理边界",
            status: vpnStatus,
            detail: vpnReport.summary,
            checkedAt: now
        )

        // 4. 全部 Space 实时健康状态
        var summaries: [SpaceHealthSummary] = []
        for space in store.spaces {
            let isActive = (space.id == store.activeSpaceID)
            let dataStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
            let actualConfigs = dataStore.proxyConfigurations
            let boundCount = actualConfigs.count

            let webKitStatus: CheckStatus
            let webKitBindingLabel: String
            let webKitDetail: String
            if !space.proxyEnabled || space.proxy.kind == .none {
                if boundCount == 0 {
                    webKitStatus = .warning
                    webKitBindingLabel = "离线未绑定"
                    webKitDetail = "空间处于离线状态（未绑定直连）"
                } else {
                    webKitStatus = .error
                    webKitBindingLabel = "检测到配置不匹配"
                    webKitDetail = "代理已关闭但仍残留 \(boundCount) 条绑定"
                }
            } else if boundCount > 0 {
                let expectedConfigs = try? ProxyManager.proxyConfigurations(for: space.proxy)
                switch ProxyManager.verifyProxyConfigurations(actual: actualConfigs, expected: expectedConfigs, proxy: space.proxy) {
                case .verified(let detail):
                    webKitStatus = .healthy
                    webKitBindingLabel = "已配置并验证"
                    webKitDetail = detail
                case .unconfirmed:
                    webKitStatus = .unknown
                    webKitBindingLabel = "已配置（系统 API 无法确认）"
                    webKitDetail = "代理配置存在（共 \(boundCount) 条，allowFailover=false）；iOS 公开 API 无法读取协议类型/目标地址/端口，不代表代理失效，也不代表已完成完整校验"
                case .mismatch(let detail):
                    webKitStatus = .error
                    webKitBindingLabel = "检测到配置不匹配"
                    webKitDetail = detail
                }
            } else if isActive {
                webKitStatus = .error
                webKitBindingLabel = "检测到配置不匹配（绑定为空）"
                webKitDetail = "当前活动空间的 WebKit 数据仓库代理绑定为空"
            } else {
                let hasPriorUse = space.lastUsedAt != nil || space.pinnedExitIP != nil || space.lastAppliedNode != nil
                webKitStatus = .unknown
                if hasPriorUse {
                    webKitBindingLabel = "未在当前会话激活"
                    webKitDetail = "非活动空间在当前会话尚未加载或绑定，切换激活后将自动重新绑定代理"
                } else {
                    webKitBindingLabel = "未初始化（冷空间）"
                    webKitDetail = "尚未打开过该空间，WebKit 数据仓库尚未初始化绑定"
                }
            }

            let spaceCoreStatus: CheckStatus
            let spaceCoreDetail: String
            let spacePortStatus: CheckStatus
            let spacePortDetail: String

            if !space.proxyEnabled || space.proxy.kind == .none {
                spaceCoreStatus = .warning
                spaceCoreDetail = "代理未启用，保持离线"
                spacePortStatus = .warning
                spacePortDetail = "离线状态不监听端口"
            } else if space.proxy.kind == .local {
                if isActive {
                    let ownerMatches = (snapshot.ownerID == space.id)
                    let isRunning = (snapshot.state == .running && ownerMatches)
                    spaceCoreStatus = isRunning ? .healthy : .error
                    spaceCoreDetail = isRunning
                        ? "Core 运行中（\(snapshot.nodeLabel ?? space.proxy.nodeLabel ?? "已绑定")）"
                        : "活动空间 Core 未就绪（状态：\(snapshot.state.label)）"

                    if let reachable = activePortReachable {
                        spacePortStatus = reachable ? .healthy : .error
                        spacePortDetail = reachable
                            ? "127.0.0.1:\(CoreManager.spacePort) 可达"
                            : "127.0.0.1:\(CoreManager.spacePort) 无响应"
                    } else {
                        spacePortStatus = .unknown
                        spacePortDetail = "未执行本地端口探测"
                    }
                } else {
                    spaceCoreStatus = .unknown
                    spaceCoreDetail = "非活动空间不独占共享 Core，切换激活后可实时检测"
                    spacePortStatus = .unknown
                    spacePortDetail = "非活动空间未占用 \(CoreManager.spacePort) 端口"
                }
            } else {
                spaceCoreStatus = .healthy
                spaceCoreDetail = "\(space.proxy.kind.rawValue.uppercased()) 直连代理（无需本地 Core）"
                if let host = space.proxy.host, !host.isEmpty, let port = space.proxy.port, (1...65535).contains(port) {
                    let remoteReachable = await probeRemotePort(host, port)
                    if remoteReachable == true {
                        spacePortStatus = .healthy
                        spacePortDetail = "远端端口 \(host):\(port) 探测可达"
                    } else if remoteReachable == false {
                        spacePortStatus = .error
                        spacePortDetail = "远端端口 \(host):\(port) 不可达"
                    } else {
                        spacePortStatus = .unknown
                        spacePortDetail = "远端端口 \(host):\(port) 无法检测"
                    }
                } else {
                    spacePortStatus = .error
                    spacePortDetail = "远端代理主机或端口配置无效"
                }
            }

            let coherenceStatus: CheckStatus
            let coherenceDetail: String
            let effectiveCountry = space.pinnedExitCountry ?? space.proxy.country
            if !AIRegionPolicy.isSupportedFingerprint(
                timeZoneID: space.fingerprint.timeZoneID,
                locale: space.fingerprint.locale,
                language: space.fingerprint.language
            ) {
                coherenceStatus = .error
                coherenceDetail = "指纹时区或语言位于不支持地区"
            } else if let cc = effectiveCountry, !space.fingerprint.isCoherent(with: cc) {
                coherenceStatus = .error
                coherenceDetail = "出口地区（\(cc)）与指纹时区（\(space.fingerprint.timeZoneID)）不一致"
            } else if effectiveCountry == nil {
                coherenceStatus = .unknown
                coherenceDetail = "尚未锚定出口国家/地区"
            } else {
                coherenceStatus = .healthy
                coherenceDetail = "\(effectiveCountry ?? "--") · \(space.fingerprint.timeZoneID)"
            }

            var activeExitHealthy = false
            var effectivePortDetail = spacePortDetail
            if isActive, space.proxyEnabled, space.proxy.kind != .none, boundCount > 0 {
                let probeFn = activeProxyProbe ?? { configs in
                    await SpeedTester.httpLatency(proxyConfigs: configs, timeout: 4)
                }
                if let latencyMS = await probeFn(actualConfigs) {
                    activeExitHealthy = true
                    effectivePortDetail += " · 实测代理出口连通（\(latencyMS) ms）"
                } else {
                    effectivePortDetail += " · 实测代理出口未响应"
                }
            }

            let baseWorst = [webKitStatus, spaceCoreStatus, spacePortStatus, coherenceStatus]
                .max(by: { $0.rank < $1.rank }) ?? .unknown
            let spaceOverall: CheckStatus
            if isActive,
               spaceCoreStatus == .healthy,
               spacePortStatus == .healthy,
               coherenceStatus == .healthy,
               webKitStatus == .unknown,
               activeExitHealthy {
                // WebKit 属性本身仍诚实保留 .unknown，但 Core/端口/指纹与实测代理出口全部真实通过
                spaceOverall = .healthy
            } else {
                spaceOverall = baseWorst
            }

            summaries.append(SpaceHealthSummary(
                id: space.id,
                name: space.name,
                emoji: space.emoji,
                aiLabel: space.ai.label,
                isActive: isActive,
                overallStatus: spaceOverall,
                proxyKindLabel: space.proxy.kind.rawValue,
                proxyEnabled: space.proxyEnabled,
                webKitBoundStatus: webKitStatus,
                webKitBindingLabel: webKitBindingLabel,
                webKitBoundDetail: webKitDetail,
                coreStatus: spaceCoreStatus,
                coreDetail: spaceCoreDetail,
                portStatus: spacePortStatus,
                portDetail: effectivePortDetail,
                coherenceStatus: coherenceStatus,
                coherenceDetail: coherenceDetail,
                pinnedExitCountry: space.pinnedExitCountry,
                pinnedExitIP: space.pinnedExitIP
            ))
        }

        // 5. 汇总安全事件记录（只读脱敏、去重、按时间倒序并限流）
        let events = collectEvents(store: store, storageCheck: storageCheck)

        // 全局综合状态：包含基础设施 + 活动空间全部状态，以及非活动空间的明确异常/告警（不因未打开的非活动空间变成「无法检测」）
        var allStatuses: [CheckStatus] = [storageCheck.status, coreCheck.status, externalVPNCheck.status]
        for s in summaries {
            if s.isActive || s.overallStatus == .error || s.overallStatus == .warning {
                allStatuses.append(s.overallStatus)
            }
        }
        let globalOverall = allStatuses.max(by: { $0.rank < $1.rank }) ?? .unknown

        let result = GlobalSecuritySnapshot(
            overallStatus: globalOverall,
            checkedAt: now,
            storageCheck: storageCheck,
            coreCheck: coreCheck,
            externalVPNCheck: externalVPNCheck,
            spaceSummaries: summaries,
            recentEvents: events
        )
        latestSnapshot = result
        return result
    }

    private func evaluateStorage(
        store: SpaceStore,
        subscriptionStore: SubscriptionStore,
        spacesURL: URL,
        subscriptionsURL: URL,
        logURL: URL,
        spaceReadHandler: (URL) throws -> [Space],
        subscriptionReadHandler: (URL) throws -> [Subscription],
        now: Date
    ) -> GlobalCheckItem {
        if let err = store.persistenceError ?? subscriptionStore.persistenceError {
            return GlobalCheckItem(
                id: "storage",
                title: "本地加密存储与日志",
                status: .error,
                detail: "存储已锁定：\(err)",
                checkedAt: now
            )
        }
        if let logErr = CrashTrace.lastError {
            return GlobalCheckItem(
                id: "storage",
                title: "本地加密存储与日志",
                status: .warning,
                detail: "运行日志存在异常：\(logErr.localizedDescription)",
                checkedAt: now
            )
        }
        let fm = FileManager.default
        let spacesExists = fm.fileExists(atPath: spacesURL.path)
        let subsExists = fm.fileExists(atPath: subscriptionsURL.path)

        if spacesExists {
            guard SecureFileStore.isEncrypted(spacesURL) else {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .error,
                    detail: "spaces.json 尚未完成 AES-GCM 加密封装",
                    checkedAt: now
                )
            }
            do {
                _ = try spaceReadHandler(spacesURL)
            } catch SecureFileStore.StoreError.keychain, SecureFileStore.StoreError.keychainUnavailable {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .unknown,
                    detail: "Keychain 暂不可用，无法验证 spaces.json 解密",
                    checkedAt: now
                )
            } catch {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .error,
                    detail: "spaces.json AES-GCM 解密或 JSON 解码校验失败",
                    checkedAt: now
                )
            }
        }

        if subsExists {
            guard SecureFileStore.isEncrypted(subscriptionsURL) else {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .error,
                    detail: "subscriptions.json 尚未完成 AES-GCM 加密封装",
                    checkedAt: now
                )
            }
            do {
                _ = try subscriptionReadHandler(subscriptionsURL)
            } catch SecureFileStore.StoreError.keychain, SecureFileStore.StoreError.keychainUnavailable {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .unknown,
                    detail: "Keychain 暂不可用，无法验证 subscriptions.json 解密",
                    checkedAt: now
                )
            } catch {
                return GlobalCheckItem(
                    id: "storage",
                    title: "本地加密存储与日志",
                    status: .error,
                    detail: "subscriptions.json AES-GCM 解密或 JSON 解码校验失败",
                    checkedAt: now
                )
            }
        }

        if fm.fileExists(atPath: logURL.path) && !CrashTrace.isValidLogFile(logURL) {
            return GlobalCheckItem(
                id: "storage",
                title: "本地加密存储与日志",
                status: .warning,
                detail: "运行轨迹日志格式异常，已停止追加写入",
                checkedAt: now
            )
        }

        let encryptedCount = [spacesExists, subsExists].filter { $0 }.count
        return GlobalCheckItem(
            id: "storage",
            title: "本地加密存储与日志",
            status: .healthy,
            detail: encryptedCount > 0
                ? "已通过 \(encryptedCount) 份配置文件的 AES-GCM 解密与 JSON 完整性校验"
                : "尚无持久化配置文件，存储保护机制就绪",
            checkedAt: now
        )
    }

    private func evaluateCore(
        snapshot: (state: CoreManager.CoreState, ownerID: UUID?, port: Int?, nodeLabel: String?),
        activeSpace: Space?,
        portReachable: Bool?,
        now: Date
    ) -> GlobalCheckItem {
        if case .failed(let msg) = snapshot.state {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .error,
                detail: "内核异常：\(msg)",
                checkedAt: now
            )
        }
        guard let activeSpace else {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .warning,
                detail: "当前无活动 Space，内核处于停止状态",
                checkedAt: now
            )
        }
        if !activeSpace.proxyEnabled || activeSpace.proxy.kind == .none {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .warning,
                detail: "当前活动 Space（\(activeSpace.name)）未开启代理，保持离线",
                checkedAt: now
            )
        }
        if activeSpace.proxy.kind != .local {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .healthy,
                detail: "当前活动 Space 使用 \(activeSpace.proxy.kind.rawValue.uppercased()) 直连代理，无需本地内核",
                checkedAt: now
            )
        }
        guard snapshot.state == .running, snapshot.ownerID == activeSpace.id else {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .error,
                detail: "活动 Space（\(activeSpace.name)）需要本地内核，但当前状态为 \(snapshot.state.label)",
                checkedAt: now
            )
        }
        if portReachable == true {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .healthy,
                detail: "Core 运行中且 127.0.0.1:\(snapshot.port ?? CoreManager.spacePort) 可达",
                checkedAt: now
            )
        }
        if portReachable == false {
            return GlobalCheckItem(
                id: "core",
                title: "本地内核与端口（18001）",
                status: .error,
                detail: "Core 状态为 running 但 127.0.0.1:\(snapshot.port ?? CoreManager.spacePort) 端口不可达",
                checkedAt: now
            )
        }
        return GlobalCheckItem(
            id: "core",
            title: "本地内核与端口（18001）",
            status: .unknown,
            detail: "无法探测本地内核端口状态",
            checkedAt: now
        )
    }

    private func collectEvents(store: SpaceStore, storageCheck: GlobalCheckItem) -> [SecurityEventEntry] {
        var entries: [SecurityEventEntry] = []
        var seenIDs = Set<UUID>()
        let spaceNames = Dictionary(uniqueKeysWithValues: store.spaces.map { ($0.id, $0.name) })

        if storageCheck.status != .healthy {
            let storageEventID = UUID()
            seenIDs.insert(storageEventID)
            entries.append(SecurityEventEntry(
                id: storageEventID,
                timestamp: storageCheck.checkedAt,
                spaceID: nil,
                spaceName: "全局存储",
                severity: storageCheck.status,
                category: "storage",
                summary: storageCheck.detail
            ))
        }

        for rec in SwitchDiagnostics.shared.switches.reversed() {
            if let cat = rec.errorCategory, let sum = rec.errorSummary, seenIDs.insert(rec.id).inserted {
                entries.append(SecurityEventEntry(
                    id: rec.id,
                    timestamp: rec.switchStartedAt,
                    spaceID: rec.toSpaceID,
                    spaceName: rec.toSpaceName,
                    severity: .error,
                    category: cat,
                    summary: sum
                ))
            }
        }

        for ev in SwitchDiagnostics.shared.events.reversed().prefix(40) {
            let sev = Self.classifyDiagnosticEvent(stage: ev.stage, detail: ev.detail)
            if sev != .healthy, seenIDs.insert(ev.id).inserted {
                entries.append(SecurityEventEntry(
                    id: ev.id,
                    timestamp: ev.timestamp,
                    spaceID: ev.spaceID,
                    spaceName: ev.spaceID.flatMap { spaceNames[$0] } ?? "全局",
                    severity: sev,
                    category: ev.stage,
                    summary: ev.detail
                ))
            }
        }

        entries.sort { $0.timestamp > $1.timestamp }
        var deduped: [SecurityEventEntry] = []
        var seenKeys = Set<String>()
        for entry in entries {
            let key = "\(entry.spaceID?.uuidString ?? "global")|\(entry.severity.rawValue)|\(entry.category)|\(entry.summary)"
            if seenKeys.insert(key).inserted {
                deduped.append(entry)
                if deduped.count >= 20 { break }
            }
        }
        return deduped
    }

    func exportSanitizedReport(snapshot: GlobalSecuritySnapshot) -> String {
        let fmt = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("=== Kairo Sentinel 本地安全报告 ===")
        lines.append("生成时间：\(fmt.string(from: snapshot.checkedAt))")
        lines.append("全局状态：\(snapshot.overallStatus.rawValue)")
        lines.append("")
        lines.append("[基础设施检测]")
        for item in [snapshot.storageCheck, snapshot.coreCheck, snapshot.externalVPNCheck] {
            lines.append("- \(item.title)：[\(item.status.rawValue)] \(item.detail)")
        }
        lines.append("")
        lines.append("[Space 健康状态（共 \(snapshot.spaceSummaries.count) 个）]")
        for sp in snapshot.spaceSummaries {
            let activeTag = sp.isActive ? " [当前]" : ""
            lines.append("• \(sp.emoji) \(sp.name)\(activeTag)（\(sp.aiLabel)）：\(sp.overallStatus.rawValue)")
            lines.append("  WebKit：[\(sp.webKitBoundStatus.rawValue) · \(sp.webKitBindingLabel)] \(sp.webKitBoundDetail)")
            lines.append("  Core：[\(sp.coreStatus.rawValue)] \(sp.coreDetail)")
            lines.append("  端口：[\(sp.portStatus.rawValue)] \(sp.portDetail)")
            lines.append("  地区/指纹：[\(sp.coherenceStatus.rawValue)] \(sp.coherenceDetail)")
        }
        lines.append("")
        lines.append("[异常与告警事件（\(snapshot.recentEvents.count) 条）]")
        if snapshot.recentEvents.isEmpty {
            lines.append("- 无异常事件")
        } else {
            for ev in snapshot.recentEvents.prefix(20) {
                lines.append("- [\(fmt.string(from: ev.timestamp))] [\(ev.severity.rawValue)] \(ev.spaceName) | \(ev.category)：\(ev.summary)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
