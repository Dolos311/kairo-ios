import Foundation
import WebKit

/// 代理订阅存在 App 这一层，不存在每个空间里。
///
/// 这样做的原因：订阅链接是一份账号密码一样的秘密，
/// 每个空间都存一份就是多一份泄露面；空间创建时只需要
/// 从订阅里挑一个节点（`ProxyConfig` 记下节点名字和订阅 ID），
/// 不需要自己再导一次链接。
///
/// - 导入只接受 HTTPS（订阅链接带 token，是秘密）。
/// - 导入失败不清空旧节点：旧节点继续用。
/// - 节点凭证（密码 / UUID）v0.1 存在 subscriptions.json，
///   v0.2 移到 Keychain。
@MainActor
final class SubscriptionStore: ObservableObject {
    @Published private(set) var subscriptions: [Subscription] = []
    @Published private(set) var persistenceError: String?
    @Published private(set) var lastRefreshErrors: [UUID: String] = [:]
    private var persistenceLocked = false
    private var inFlightImports: [String: Task<Subscription, Error>] = [:]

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
        self.fileURL = fileURL ?? SecureFileStore.protectedConfigURL(filename: "subscriptions.json")
        self.legacyFileURL = legacyFileURL ?? (fileURL == nil ? SecureFileStore.legacyConfigURL(filename: "subscriptions.json") : nil)
        self.writeHandler = writeHandler
        self.readHandler = readHandler
        load()
    }

    /// 所有订阅里的全部节点（配上它属于哪个订阅）。
    var allNodes: [(subscription: Subscription, node: ProxyNode)] {
        subscriptions.flatMap { sub in sub.nodes.map { (sub, $0) } }
    }

    /// 导入一个订阅链接。返回导进来的订阅（含跳过的节点，
    /// 界面上要把跳过的也写清楚，不能悄悄少了）。
    func importSubscription(urlString: String, name: String?) async throws -> Subscription {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else {
            throw ProxyManager.ProxyError.insecureSubscriptionURL
        }
        let key = url.absoluteString
        if let existingTask = inFlightImports[key] {
            return try await existingTask.value
        }
        let task = Task { @MainActor [weak self] () throws -> Subscription in
            guard let self else { throw ProxyManager.ProxyError.subscriptionFetchFailed }
            defer { self.inFlightImports.removeValue(forKey: key) }
            var sub = try await ProxyManager.importSubscription(url: url, name: name ?? url.host ?? "订阅")
            let backup = self.subscriptions
            if let index = self.subscriptions.firstIndex(where: { $0.url == url }) {
                sub.id = self.subscriptions[index].id
                self.subscriptions[index] = sub
            } else {
                self.subscriptions.append(sub)
            }
            do {
                try self.saveOrThrow()
                return sub
            } catch {
                self.subscriptions = backup
                throw error
            }
        }
        inFlightImports[key] = task
        return try await task.value
    }

    func deleteSubscription(_ subscription: Subscription) {
        let backup = subscriptions
        subscriptions.removeAll { $0.id == subscription.id }
        do {
            try saveOrThrow()
        } catch {
            subscriptions = backup
        }
    }

    func setInsecureConfirmed(_ confirmed: Bool, for nodeID: UUID, in subscriptionID: UUID) throws {
        guard let subIdx = subscriptions.firstIndex(where: { $0.id == subscriptionID }),
              let nodeIdx = subscriptions[subIdx].nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        let backup = subscriptions
        subscriptions[subIdx].nodes[nodeIdx].allowInsecureConfirmed = confirmed
        do {
            try saveOrThrow()
        } catch {
            subscriptions = backup
            throw error
        }
    }

    func setQuarantined(_ quarantined: Bool, for nodeID: UUID, in subscriptionID: UUID) throws {
        guard let subIdx = subscriptions.firstIndex(where: { $0.id == subscriptionID }),
              let nodeIdx = subscriptions[subIdx].nodes.firstIndex(where: { $0.id == nodeID }) else { return }
        let backup = subscriptions
        subscriptions[subIdx].nodes[nodeIdx].quarantined = quarantined
        do {
            try saveOrThrow()
            RuntimeAuditLog.shared.record(
                module: "NodeQuarantine",
                status: quarantined ? .warn : .ok,
                detail: "node=\(subscriptions[subIdx].nodes[nodeIdx].label) quarantined=\(quarantined)"
            )
        } catch {
            subscriptions = backup
            throw error
        }
    }

    func refresh(_ subscription: Subscription) async throws -> Int {
        do {
            let sub = try await importSubscription(urlString: subscription.url.absoluteString, name: subscription.name)
            lastRefreshErrors.removeValue(forKey: subscription.id)
            RuntimeAuditLog.shared.record(module: "SubRefresh", status: .ok, detail: "name=\(sub.name) nodes=\(sub.nodes.count)")
            return sub.nodes.count
        } catch {
            lastRefreshErrors[subscription.id] = error.localizedDescription
            RuntimeAuditLog.shared.record(module: "SubRefresh", status: .warn, detail: "name=\(subscription.name) err=\(error.localizedDescription)")
            throw error
        }
    }

    /// 打开 App 时调一次：超过 autoUpdateHours（默认 12 小时）没更新的
    /// 订阅，悄悄拉一次新的——节点死了、换了、加了，不用用户手动重导。
    /// 一个一个来，单个失败不影响别的，也不清空旧节点。
    /// 做法按 Hiddify / Sub-Store 的订阅自动更新（已经在致谢里）。
    func refreshAllIfNeeded() async {
        for sub in subscriptions {
            guard sub.autoUpdateHours > 0 else { continue }
            let stale = Date().timeIntervalSince(sub.lastUpdated) > Double(sub.autoUpdateHours) * 3600
            guard stale else { continue }
            try? await refresh(sub)
        }
    }

    /// 手动刷新全部订阅（设置里的“全部刷新”按钮）。
    /// 返回成功刷新的订阅个数；失败的订阅保留旧节点。
    func refreshAll() async -> Int {
        var ok = 0
        for sub in subscriptions {
            do { _ = try await refresh(sub); ok += 1 } catch { continue }
        }
        return ok
    }

    func subscription(id: UUID?) -> Subscription? {
        guard let id else { return nil }
        return subscriptions.first { $0.id == id }
    }

    func node(subscriptionID: UUID?, label: String?) -> ProxyNode? {
        guard let subscriptionID, let label else { return nil }
        return subscription(id: subscriptionID)?.nodes.first { $0.label == label }
    }

    private func load() {
        do {
            guard let result = try SecureFileStore.loadWithRecovery(
                primaryURL: fileURL,
                legacyURL: legacyFileURL,
                readHandler: readHandler,
                writeHandler: writeHandler
            ) as SecureFileStore.RecoveryResult<[Subscription]>? else { return }
            subscriptions = result.value
            if !SecureFileStore.isEncrypted(fileURL) { save() }
        } catch {
            persistenceLocked = true
            persistenceError = error.localizedDescription
        }
    }

    func saveOrThrow() throws {
        guard !persistenceLocked else {
            throw SpaceStore.PersistenceError.vaultLocked(persistenceError)
        }
        do {
            let data = try JSONEncoder().encode(subscriptions)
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
