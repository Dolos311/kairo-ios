import Foundation
import Combine
import WebKit

/// Owns all Spaces. Single source of truth.
/// Only ONE Space is active at a time on iOS — that is the lightweight rule.
/// Switching destroys the old WKWebView and builds a new one from the new
/// Space's data store. Data stores persist; WebViews do not.
@MainActor
final class SpaceStore: ObservableObject {
    enum PersistenceError: LocalizedError {
        case vaultLocked(String?)

        var errorDescription: String? {
            switch self {
            case .vaultLocked(let reason):
                return reason ?? "加密存储已锁定，为保护原有空间数据，本次写入已中止。"
            }
        }
    }

    @Published private(set) var spaces: [Space] = []
    @Published private(set) var activeSpaceID: UUID?
    /// 递增切换序号：防止快速连续切空间时，旧异步代理/校验回调覆盖当前空间状态。
    @Published private(set) var switchSeq: UInt64 = 0
    /// 当前空间出口 IP 与其他空间的碰撞提醒（空数组表示无碰撞）。
    @Published private(set) var exitIPCollisions: [UUID: [String]] = [:]

    func isCurrentSwitch(_ seq: UInt64, spaceID: UUID) -> Bool {
        switchSeq == seq && activeSpaceID == spaceID
    }
    @Published private(set) var persistenceError: String?
    @Published private(set) var externalVPNReport: ProxyManager.ExternalVPNReport = ProxyManager.detectExternalVPN()
    private var persistenceLocked = false
    private var recoveryTasks: [UUID: Task<ProxyRecoveryResult, Never>] = [:]

    struct ProxyRecoveryResult: Sendable, Equatable {
        let spaceID: UUID
        let succeeded: Bool
        let stage: String
        let message: String
        let exitIP: String?
        let countryCode: String?
        let externalVPN: ProxyManager.ExternalVPNReport
    }

    var activeSpace: Space? { spaces.first { $0.id == activeSpaceID } }

    private let fileURL: URL
    private let legacyFileURL: URL?
    private let writeHandler: (Data, URL) throws -> Void
    private let readHandler: (URL) throws -> Data?

    init(
        fileURL: URL? = nil,
        legacyFileURL: URL? = nil,
        writeHandler: @escaping (Data, URL) throws -> Void = { data, url in try SecureFileStore.write(data, to: url) },
        readHandler: @escaping (URL) throws -> Data? = { url in try SecureFileStore.read(from: url) }
    ) {
        self.fileURL = fileURL ?? SecureFileStore.protectedConfigURL(filename: "spaces.json")
        self.legacyFileURL = legacyFileURL ?? (fileURL == nil ? SecureFileStore.legacyConfigURL(filename: "spaces.json") : nil)
        self.writeHandler = writeHandler
        self.readHandler = readHandler
        load()
    }

    /// 完整创建（新建空间表单用）：头像、名字、随机指纹、代理、AI 一次定好。
    /// 指纹在创建时生成，创建后不再变；代理从订阅里挑一个节点；
    /// AI 决定这个空间的首页（Muse / ChatGPT / Claude / Grok / 自定义网址）。
    func createSpace(name: String, colorHex: String = "#5B8DEF", emoji: String,
                     fingerprint: FingerprintProfile, proxy: ProxyConfig,
                     avatarImageData: Data? = nil,
                     ai: AIProvider = .muse, homepageURL: String? = nil,
                     setupConfirmed: Bool = true,
                     lockdownMode: Bool = false,
                     canvasFarbling: Bool = false) {
        var space = Space(name: name, colorHex: colorHex, emoji: emoji,
                          fingerprint: fingerprint, proxy: proxy,
                          avatarImageData: avatarImageData,
                          ai: ai, homepageURL: homepageURL,
                          setupConfirmed: setupConfirmed,
                          lockdownMode: lockdownMode,
                          canvasFarbling: canvasFarbling)
        space.lastUsedAt = Date()
        let backupSpaces = spaces
        let backupActive = activeSpaceID
        spaces.append(space)
        activeSpaceID = space.id
        do {
            try saveOrThrow()
        } catch {
            spaces = backupSpaces
            activeSpaceID = backupActive
        }
    }


    /// 提交引导登录完成后确认保存的新空间（已包含登录 Cookie 的独立数据仓库）。
    func commitSpace(_ space: Space) {
        var finalized = space
        finalized.setupConfirmed = true
        finalized.lastUsedAt = Date()
        let backupSpaces = spaces
        let backupActive = activeSpaceID
        if let i = spaces.firstIndex(where: { $0.id == finalized.id }) {
            spaces[i] = finalized
        } else {
            spaces.append(finalized)
        }
        activeSpaceID = finalized.id
        do {
            try saveOrThrow()
        } catch {
            spaces = backupSpaces
            activeSpaceID = backupActive
        }
    }

    static func discardDraftDataStore(id: UUID) async {
        let store = WKWebsiteDataStore(forIdentifier: id)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                             modifiedSince: Date.distantPast) { cont.resume() }
        }
    }

    /// 编辑空间：改名字、头像、代理。指纹不参与编辑——
    /// 指纹创建时定死，改了等于换了一个人，会被关联。
    func updateSpace(_ space: Space) {
        guard let i = spaces.firstIndex(where: { $0.id == space.id }) else { return }
        let backup = spaces[i]
        spaces[i] = space
        do {
            try saveOrThrow()
        } catch {
            spaces[i] = backup
        }
    }

    /// 把订阅里的一个节点配成一个空间的代理。
    /// HTTP / SOCKS5 直接指过去；VMess / VLESS / Trojan / SS
    /// 指到这个空间的本地监听（127.0.0.1:18001 起），由 v0.3 的
    /// 进程内内核（libbox）提供。
    static func proxyConfig(for node: ProxyNode, subscriptionID: UUID, spaceIndex: Int) -> ProxyConfig {
        switch node.kind {
        case .http, .socks5:
            return ProxyConfig(kind: node.kind, host: node.host, port: node.port,
                               username: node.username, password: node.password,
                               localPort: nil, nodeLabel: node.label,
                               country: node.country, subscriptionID: subscriptionID.uuidString)
        case .local:
            return ProxyConfig(kind: .local, host: nil, port: nil,
                               username: nil, password: nil,
                               localPort: CoreManager.spacePort,
                               nodeLabel: node.label,
                               country: node.country, subscriptionID: subscriptionID.uuidString)
        case .none:
            return .none
        }
    }

    /// 给一个空间换代理：改配置、保存、立刻用到它自己的数据仓库上。
    /// 换代理就是打开代理：选了节点，开关就是开的。
    /// 换完调用方刷新网页即可；失败（比如节点不通）时空间保持离线，
    /// 不会悄悄直连。
    /// 重新计算全部空间之间的出口 IP 碰撞表（新增/更新/删除/启动时统一调用）。
    private func refreshExitIPCollisions(logFor spaceID: UUID? = nil) {
        var next: [UUID: [String]] = [:]
        for sp in spaces {
            guard let ip = sp.pinnedExitIP, !ip.isEmpty else { continue }
            let hits = ProxyManager.detectExitIPCollisions(for: sp.id, exitIP: ip, among: spaces)
            if !hits.isEmpty {
                next[sp.id] = hits
            }
        }
        exitIPCollisions = next
        if let sid = spaceID,
           let hits = next[sid],
           let name = spaces.first(where: { $0.id == sid })?.name {
            RuntimeAuditLog.shared.record(module: "ExitCollision", status: .warn, detail: "space=\(name) sharesIPWith=\(hits.joined(separator: ","))")
        }
    }

    func updatePinnedExitIP(_ ip: String, countryCode: String? = nil, for spaceID: UUID) {
        guard let i = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        let cc = countryCode?.uppercased()
        let changed = spaces[i].pinnedExitIP != ip || (cc != nil && spaces[i].pinnedExitCountry != cc)
        if changed {
            spaces[i].pinnedExitIP = ip
            if let cc { spaces[i].pinnedExitCountry = cc }
            save()
        }
        refreshExitIPCollisions(logFor: spaceID)
    }

    func updateAccountEmail(_ email: String?, for spaceID: UUID) {
        guard let i = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        let cleaned = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (cleaned?.isEmpty == false) ? cleaned : nil
        guard spaces[i].accountEmail != normalized else { return }
        spaces[i].accountEmail = normalized
        save()
    }

    func updateWebZoom(_ percent: Int, for spaceID: UUID) {
        guard let i = spaces.firstIndex(where: { $0.id == spaceID }) else { return }
        let clamped = max(80, min(125, percent))
        guard (spaces[i].webZoomPercent ?? 100) != clamped else { return }
        spaces[i].webZoomPercent = clamped
        save()
    }

    func resolveTransitNode(for space: Space, subscriptionStore: SubscriptionStore) -> ProxyNode? {
        guard let subIDStr = space.proxy.transitSubscriptionID,
              let subID = UUID(uuidString: subIDStr),
              let label = space.proxy.transitNodeLabel else { return nil }
        return subscriptionStore.node(subscriptionID: subID, label: label)
    }

    /// 离线页一键切换同地区可用节点（优先选择测速最快的存活节点）。
    func switchToBackupNodeInSameRegion(
        for spaceID: UUID,
        subscriptionStore: SubscriptionStore,
        speedTestStore: SpeedTestStore
    ) async -> (switched: Bool, message: String) {
        guard let space = spaces.first(where: { $0.id == spaceID }) else {
            return (false, "未找到目标空间")
        }
        let targetCountry = (space.proxy.country ?? space.pinnedExitCountry)?.uppercased()
        let candidates = subscriptionStore.subscriptions.flatMap { sub in
            sub.nodes.map { (subID: sub.id, node: $0) }
        }.filter { item in
            let node = item.node
            guard !node.quarantined else { return false }
            guard node.label != space.proxy.nodeLabel else { return false }
            guard AIRegionPolicy.isSupported(countryCode: node.country) else { return false }
            if case .failed = speedTestStore.result(for: node.id) { return false }
            if let targetCountry, !targetCountry.isEmpty {
                return node.country?.uppercased() == targetCountry
            }
            return space.fingerprint.isCoherent(with: node.country)
        }.sorted { a, b in
            let la: Int = { if case .ms(let v) = speedTestStore.result(for: a.node.id) { return v }; return Int.max }()
            let lb: Int = { if case .ms(let v) = speedTestStore.result(for: b.node.id) { return v }; return Int.max }()
            return la < lb
        }
        guard !candidates.isEmpty else {
            return (false, "同地区暂无其他可用节点，请在设置中导入或测速节点")
        }
        for candidate in candidates.prefix(3) {
            do {
                try await applyProxy(node: candidate.node, subscriptionID: candidate.subID, to: space)
                return (true, "已切换至 \(candidate.node.label)")
            } catch {
                continue
            }
        }
        return (false, "同地区备选节点均未通过连通性校验")
    }

    /// 事务化应用代理配置：
    /// 1) 保存旧空间配置与旧内核节点；2) 暂存并验证新节点；3) 全部通过后再提交；
    /// 4) 失败时恢复旧节点、重启/重载旧内核并重新验证旧节点与数据仓库；
    /// 5) 若旧节点恢复也失败，则保持空间离线（绝不直连）。
    func applyProxy(node: ProxyNode, subscriptionID: UUID, to space: Space, previousNode: ProxyNode? = nil) async throws {
        guard let index = spaces.firstIndex(where: { $0.id == space.id }) else { return }
        let previousSpace = spaces[index]
        let isActiveTarget = (activeSpaceID == previousSpace.id || activeSpaceID == nil)
        let coreBackup = CoreManager.shared.activeNodeSnapshot()
        let resolvedOldNode: ProxyNode? = previousNode ?? previousSpace.lastAppliedNode ?? (coreBackup?.id == previousSpace.id ? coreBackup?.node : nil)

        var updated = previousSpace
        var cfg = Self.proxyConfig(for: node, subscriptionID: subscriptionID, spaceIndex: index)
        cfg.transitNodeLabel = previousSpace.proxy.transitNodeLabel
        cfg.transitSubscriptionID = previousSpace.proxy.transitSubscriptionID
        cfg.enableIPv6 = previousSpace.proxy.enableIPv6
        cfg.sessionSeed = previousSpace.proxy.sessionSeed
        updated.proxy = cfg
        updated.proxyEnabled = true
        updated.lastAppliedNode = (node.kind == .none ? nil : node)

        let dataStore = WKWebsiteDataStore(forIdentifier: previousSpace.dataStoreID)
        let previousProxyConfigs = dataStore.proxyConfigurations
        do {
            if isActiveTarget {
                if updated.proxy.kind == .local {
                    try await CoreManager.shared.startCore(for: updated, node: node)
                } else {
                    CoreManager.shared.stopCore(for: previousSpace)
                }
                try await ProxyManager.apply(space: updated, to: dataStore)
            } else {
                // 非活动空间：不打断当前活动空间内核；local 节点使用独立测速服务验证，HTTP/SOCKS5 直接验证。
                if updated.proxy.kind == .local {
                    _ = try SingBoxConfig.build(node: node, localPort: CoreManager.spacePort)
                    let (ms, err) = await CoreManager.shared.testNode(node)
                    guard ms != nil else {
                        throw ProxyManager.ProxyError.proxyUnreachable(err ?? "节点连通校验失败")
                    }
                    dataStore.proxyConfigurations = try ProxyManager.proxyConfigurations(for: updated.proxy)
                } else {
                    try await ProxyManager.apply(space: updated, to: dataStore)
                }
            }
            spaces[index] = updated
            try saveOrThrow()
            SwitchDiagnostics.shared.markProxyApplied(
                spaceID: updated.id,
                dataStoreID: updated.dataStoreID,
                healthPassed: true,
                summary: "applied \(node.label)"
            )
        } catch {
            // 回滚内存、数据仓库与内核状态，并重新验证旧节点；持久化或旧节点恢复失败时保持离线（绝不直连）。
            CoreManager.shared.invalidateNodeVerification(for: node)
            spaces[index] = previousSpace
            var rollbackSucceeded = false
            if previousSpace.proxyEnabled && previousSpace.proxy.kind != .none {
                do {
                    if isActiveTarget {
                        if previousSpace.proxy.kind == .local {
                            if let resolvedOldNode {
                                try await CoreManager.shared.startCore(for: previousSpace, node: resolvedOldNode)
                                try await ProxyManager.apply(space: previousSpace, to: dataStore)
                                rollbackSucceeded = true
                            }
                        } else {
                            CoreManager.shared.stopCore(for: updated)
                            try await ProxyManager.apply(space: previousSpace, to: dataStore)
                            rollbackSucceeded = true
                        }
                    } else {
                        dataStore.proxyConfigurations = previousProxyConfigs
                        rollbackSucceeded = true
                    }
                } catch {
                    rollbackSucceeded = false
                }
            } else {
                if isActiveTarget {
                    CoreManager.shared.stopCore(for: updated)
                }
                dataStore.proxyConfigurations = []
                rollbackSucceeded = true
            }

            if rollbackSucceeded {
                spaces[index] = previousSpace
                try? saveOrThrow()
                SwitchDiagnostics.shared.recordError(
                    spaceID: previousSpace.id,
                    category: "proxy_apply_rollback_restored",
                    summary: error.localizedDescription
                )
            } else {
                if isActiveTarget {
                    CoreManager.shared.stopSpaceCore()
                }
                dataStore.proxyConfigurations = []
                var offlineSpace = previousSpace
                offlineSpace.proxyEnabled = false
                spaces[index] = offlineSpace
                try? saveOrThrow()
                SwitchDiagnostics.shared.recordError(
                    spaceID: previousSpace.id,
                    category: "proxy_rollback_offline",
                    summary: "restore failed; forced offline: \(error.localizedDescription)"
                )
            }
            throw error
        }
    }

    /// 代理开关：关了这个空间就离线，不会直连；开了就用它配好的节点。
    /// 开关本身不换节点——开了但没配过节点，还是离线，等用户挑一个。
    func setProxyEnabled(_ enabled: Bool, for space: Space) {
        guard let index = spaces.firstIndex(where: { $0.id == space.id }) else { return }
        let backup = spaces[index]
        var updated = space
        updated.proxyEnabled = enabled
        spaces[index] = updated
        do {
            try saveOrThrow()
        } catch {
            spaces[index] = backup
            return
        }
        // 仅在配置持久化成功后才关闭内核，避免内存与磁盘状态不一致。
        if !enabled {
            CoreManager.shared.stopCore(for: space)
        }
    }

    func isRecoveringProxy(for spaceID: UUID) -> Bool {
        recoveryTasks[spaceID] != nil
    }

    /// 为指定空间执行真实、幂等、并发安全的代理恢复流程：
    /// 1) 同一空间并发点击或前后台同时触发时复用同一个恢复任务；
    /// 2) 绝不触碰其他空间的 WKWebsiteDataStore、Cookie、登录态与指纹；
    /// 3) 即使 proxyEnabled 原来已是 true，也会真实检查并重载 Core / 绑定 WebKit / 复核出口；
    /// 4) 任何阶段失败均保持空间离线并清空该空间的代理绑定（绝不直连）。
    @discardableResult
    func recoverProxy(for spaceID: UUID, subscriptionStore: SubscriptionStore) async -> ProxyRecoveryResult {
        if let existing = recoveryTasks[spaceID] {
            return await existing.value
        }
        let task = Task { @MainActor [weak self] () -> ProxyRecoveryResult in
            guard let self else {
                return ProxyRecoveryResult(
                    spaceID: spaceID, succeeded: false, stage: "cancelled",
                    message: "空间管理器已释放", exitIP: nil, countryCode: nil,
                    externalVPN: ProxyManager.detectExternalVPN()
                )
            }
            defer { self.recoveryTasks.removeValue(forKey: spaceID) }
            return await self.runRecoverProxy(for: spaceID, subscriptionStore: subscriptionStore)
        }
        recoveryTasks[spaceID] = task
        return await task.value
    }

    private func runRecoverProxy(for spaceID: UUID, subscriptionStore: SubscriptionStore) async -> ProxyRecoveryResult {
        let vpnReport = ProxyManager.detectExternalVPN()
        guard let index = spaces.firstIndex(where: { $0.id == spaceID }) else {
            return ProxyRecoveryResult(
                spaceID: spaceID, succeeded: false, stage: "space_lookup",
                message: "未找到目标空间", exitIP: nil, countryCode: nil, externalVPN: vpnReport
            )
        }

        var target = spaces[index]
        guard target.proxy.kind != .none else {
            return ProxyRecoveryResult(
                spaceID: spaceID, succeeded: false, stage: "config",
                message: "当前空间未绑定代理节点，请先在设置中选择节点。", exitIP: nil, countryCode: nil,
                externalVPN: vpnReport
            )
        }

        let resolvedNode: ProxyNode? = {
            guard target.proxy.kind == .local else { return nil }
            if let subID = UUID(uuidString: target.proxy.subscriptionID ?? ""),
               let label = target.proxy.nodeLabel,
               let live = subscriptionStore.node(subscriptionID: subID, label: label) {
                return live
            }
            return target.lastAppliedNode
        }()

        if target.proxy.kind == .local && resolvedNode == nil {
            let dataStore = WKWebsiteDataStore(forIdentifier: target.dataStoreID)
            dataStore.proxyConfigurations = []
            return ProxyRecoveryResult(
                spaceID: spaceID, succeeded: false, stage: "node_resolve",
                message: "未找到该空间绑定的节点配置或本地快照，请前往设置重新选择节点。",
                exitIP: nil, countryCode: nil, externalVPN: vpnReport
            )
        }

        if !target.proxyEnabled {
            let backup = spaces[index]
            target.proxyEnabled = true
            spaces[index] = target
            do {
                try saveOrThrow()
            } catch {
                spaces[index] = backup
                return ProxyRecoveryResult(
                    spaceID: spaceID, succeeded: false, stage: "persist",
                    message: "代理开关持久化失败：\(error.localizedDescription)",
                    exitIP: nil, countryCode: nil, externalVPN: vpnReport
                )
            }
        }

        let isActiveTarget = (activeSpaceID == nil || activeSpaceID == spaceID)
        let dataStore = WKWebsiteDataStore(forIdentifier: target.dataStoreID)

        let transitNode = resolveTransitNode(for: target, subscriptionStore: subscriptionStore)
        if target.proxy.kind == .local, let node = resolvedNode {
            if isActiveTarget {
                let (alive, coreErr) = await CoreManager.shared.ensureSpaceCoreAlive(for: target, node: node, transitNode: transitNode)
                guard alive else {
                    dataStore.proxyConfigurations = []
                    CoreManager.shared.stopCore(for: target)
                    SwitchDiagnostics.shared.recordError(
                        spaceID: spaceID, category: "proxy_recover_core",
                        summary: coreErr ?? "local core start failed"
                    )
                    return ProxyRecoveryResult(
                        spaceID: spaceID, succeeded: false, stage: "core",
                        message: coreErr ?? "本地内核恢复失败", exitIP: nil, countryCode: nil,
                        externalVPN: ProxyManager.detectExternalVPN()
                    )
                }
            } else {
                // 非活动空间恢复：不打断当前活动空间的 Core，仅通过独立测速服务验证节点可用性并重新绑定独立数据仓库。
                let (ms, err) = await CoreManager.shared.testNode(node)
                guard ms != nil else {
                    dataStore.proxyConfigurations = []
                    return ProxyRecoveryResult(
                        spaceID: spaceID, succeeded: false, stage: "node_probe",
                        message: err ?? "节点连通校验失败", exitIP: nil, countryCode: nil,
                        externalVPN: ProxyManager.detectExternalVPN()
                    )
                }
            }
        }

        do {
            let configs = try ProxyManager.proxyConfigurations(for: target.proxy)
            dataStore.proxyConfigurations = configs
            guard !dataStore.proxyConfigurations.isEmpty else {
                throw ProxyManager.ProxyError.proxyUnreachable("WebKit 数据仓库代理绑定为空")
            }

            if isActiveTarget || target.proxy.kind != .local {
                try await ProxyManager.apply(space: target, to: dataStore)
                let purity = await ProxyManager.checkIPPurity(proxy: target.proxy)
                guard purity.isAllowed else {
                    throw ProxyManager.ProxyError.unsupportedRegion(purity.blockedReason ?? "出口 IP 未通过安全校验")
                }
                if let cc = purity.countryCode, !target.fingerprint.isCoherent(with: cc) {
                    throw ProxyManager.ProxyError.coherenceFailed
                }
                if let node = resolvedNode {
                    CoreManager.shared.markNodeVerified(node, exitIP: purity.exitIP, countryCode: purity.countryCode)
                    if let currentIndex = spaces.firstIndex(where: { $0.id == spaceID }) {
                        var updated = spaces[currentIndex]
                        updated.lastAppliedNode = node
                        if let ip = purity.exitIP, updated.pinnedExitIP == nil {
                            updated.pinnedExitIP = ip
                            if let cc = purity.countryCode { updated.pinnedExitCountry = cc.uppercased() }
                        }
                        spaces[currentIndex] = updated
                        try? saveOrThrow()
                    }
                } else {
                    CoreManager.shared.clearNetworkChangedFlag()
                }
                SwitchDiagnostics.shared.markProxyApplied(
                    spaceID: target.id, dataStoreID: target.dataStoreID,
                    healthPassed: true, summary: "recovered: \(purity.summaryText)"
                )
                return ProxyRecoveryResult(
                    spaceID: spaceID, succeeded: true, stage: "ready",
                    message: "代理已恢复并通过出口验证",
                    exitIP: purity.exitIP, countryCode: purity.countryCode,
                    externalVPN: ProxyManager.detectExternalVPN()
                )
            } else {
                SwitchDiagnostics.shared.markProxyApplied(
                    spaceID: target.id, dataStoreID: target.dataStoreID,
                    healthPassed: true, summary: "recovered inactive space store binding"
                )
                return ProxyRecoveryResult(
                    spaceID: spaceID, succeeded: true, stage: "ready",
                    message: "已重新绑定该空间的代理配置",
                    exitIP: target.pinnedExitIP, countryCode: target.pinnedExitCountry,
                    externalVPN: ProxyManager.detectExternalVPN()
                )
            }
        } catch {
            dataStore.proxyConfigurations = []
            if isActiveTarget {
                CoreManager.shared.stopCore(for: target)
            }
            if let node = resolvedNode {
                CoreManager.shared.invalidateNodeVerification(for: node)
            }
            SwitchDiagnostics.shared.recordError(
                spaceID: spaceID, category: "proxy_recover_failed",
                summary: error.localizedDescription
            )
            return ProxyRecoveryResult(
                spaceID: spaceID, succeeded: false, stage: "verify",
                message: error.localizedDescription,
                exitIP: nil, countryCode: nil,
                externalVPN: ProxyManager.detectExternalVPN()
            )
        }
    }

    func deleteSpaceOrThrow(_ space: Space) throws {
        let backupSpaces = spaces
        let backupActive = activeSpaceID
        spaces.removeAll { $0.id == space.id }
        if activeSpaceID == space.id { activeSpaceID = spaces.max(by: { ($0.lastUsedAt ?? $0.createdAt) < ($1.lastUsedAt ?? $1.createdAt) })?.id ?? spaces.first?.id }
        do {
            try saveOrThrow()
            refreshExitIPCollisions()
        } catch {
            spaces = backupSpaces
            activeSpaceID = backupActive
            throw error
        }
        // 严格顺序：必须先持久化新空间列表，成功后再取消恢复任务、停止内核并清理登录/缓存数据。
        recoveryTasks[space.id]?.cancel()
        recoveryTasks.removeValue(forKey: space.id)
        CoreManager.shared.stopCore(for: space)
        Task { await wipeSpaceData(space) }
    }

    @discardableResult
    func deleteSpace(_ space: Space) -> Bool {
        do {
            try deleteSpaceOrThrow(space)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func refreshExternalVPNCheck(for spaceID: UUID? = nil) -> ProxyManager.ExternalVPNReport {
        let report = ProxyManager.detectExternalVPN()
        let previous = externalVPNReport
        externalVPNReport = report
        let changed = (previous.state != report.state || previous.interfaces != report.interfaces)
        if changed {
            SwitchDiagnostics.shared.logEvent(
                spaceID: spaceID ?? activeSpaceID,
                stage: "external_vpn_edge_check",
                detail: "\(report.state.rawValue) | \(report.interfaces.joined(separator: ","))"
            )
        }
        return report
    }

    func switchTo(_ space: Space) {
        guard activeSpaceID != space.id else { return }
        if let prevID = activeSpaceID, let prevTask = recoveryTasks.removeValue(forKey: prevID) {
            prevTask.cancel()
        }
        switchSeq &+= 1
        _ = SwitchDiagnostics.shared.beginSwitch(from: activeSpace, to: space)
        // 仅当目标空间不使用本地内核时关停内核；同用本地内核时由 startCore 判断是否热复用同一隧道。
        if !space.proxyEnabled || space.proxy.kind != .local {
            CoreManager.shared.stopSpaceCore()
        }
        activeSpaceID = space.id
        var updated = space
        updated.lastUsedAt = Date()
        if let i = spaces.firstIndex(where: { $0.id == space.id }) { spaces[i] = updated }
        save()
    }

    /// 清掉一个空间的全部浏览数据（Cookie、缓存、localStorage……），
    /// 空间本身留着。DuckDuckGo 的“一键清除”（Fire Button）就是这个：
    /// 点一下，这个空间就跟刚登录前一样干净。
    func wipeSpaceData(_ space: Space) async {
        let store = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                             modifiedSince: Date.distantPast) { cont.resume() }
        }
    }

    /// 换这个空间的 AI（比如 Muse 换成 ChatGPT）：
    /// 一个空间只能登录一个 AI，换了就把旧 AI 的登录数据清掉，
    /// 再把首页换成新 AI 的官网。指纹不动——换 AI 不是换人，
    /// 指纹是空间的身份，改了等于换了一个人。
    func changeAIOrThrow(_ ai: AIProvider, homepageURL: String?, for space: Space) async throws {
        guard let index = spaces.firstIndex(where: { $0.id == space.id }) else { return }
        let backup = spaces[index]
        var updated = space
        updated.ai = ai
        let home = (homepageURL?.isEmpty == false ? homepageURL! : ai.homepageURL)
        updated.homepageURL = home
        updated.lastURL = home
        // 换 AI 会清除旧网站数据；新的登录由用户在网页中完成。
        updated.setupConfirmed = true
        spaces[index] = updated
        do {
            try saveOrThrow()
        } catch {
            spaces[index] = backup
            throw error
        }
        // 仅在配置持久化成功后才清理旧 AI 的登录与缓存数据。
        await wipeSpaceData(updated)
    }

    @discardableResult
    func changeAI(_ ai: AIProvider, homepageURL: String?, for space: Space) async -> Bool {
        do {
            try await changeAIOrThrow(ai, homepageURL: homepageURL, for: space)
            return true
        } catch {
            return false
        }
    }

    private func load() {
        do {
            guard let result = try SecureFileStore.loadWithRecovery(
                primaryURL: fileURL,
                legacyURL: legacyFileURL,
                readHandler: readHandler,
                writeHandler: writeHandler,
                transform: { (items: [Space]) in
                    items.map { item in
                        var normalized = item
                        normalized.setupConfirmed = true
                        if normalized.proxy.kind == .local && normalized.proxy.localPort != CoreManager.spacePort {
                            normalized.proxy.localPort = CoreManager.spacePort
                        }
                        return normalized
                    }
                }
            ) else { return }

            let decoded = result.value
            var needsPortMigration = false
            spaces = decoded.map { item in
                var normalized = item
                normalized.setupConfirmed = true
                if normalized.proxy.kind == .local && normalized.proxy.localPort != CoreManager.spacePort {
                    normalized.proxy.localPort = CoreManager.spacePort
                    needsPortMigration = true
                }
                return normalized
            }
            activeSpaceID = spaces.max(by: { ($0.lastUsedAt ?? $0.createdAt) < ($1.lastUsedAt ?? $1.createdAt) })?.id
            refreshExitIPCollisions() ?? spaces.first?.id
            if !SecureFileStore.isEncrypted(fileURL) || decoded.contains(where: { !$0.setupConfirmed }) || needsPortMigration {
                save()
            }
        } catch {
            // 解密或解析失败时锁定持久化，绝不覆盖有效旧文件或创建空列表。
            persistenceLocked = true
            persistenceError = error.localizedDescription
        }
    }

    func saveOrThrow() throws {
        guard !persistenceLocked else {
            throw PersistenceError.vaultLocked(persistenceError)
        }
        do {
            let data = try JSONEncoder().encode(spaces)
            try writeHandler(data, fileURL)
            persistenceError = nil
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    private func save() {
        do {
            try saveOrThrow()
        } catch {
            persistenceError = error.localizedDescription
        }
    }
}
