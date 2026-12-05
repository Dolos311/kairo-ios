import SwiftUI
import WebKit

/// 缓存与存储管理：清晰查看应用整体缓存、下载/内核临时缓存，以及每个空间独立的网页数据与登录仓库大小。
struct StorageCacheView: View {
    @EnvironmentObject private var store: SpaceStore

    struct SpaceStorageInfo: Identifiable {
        let space: Space
        let diskBytes: Int64
        let cacheBytes: Int64
        let recordCount: Int
        var id: UUID { space.id }
    }

    @State private var loading = true
    @State private var spaceInfos: [SpaceStorageInfo] = []
    @State private var downloadsBytes: Int64 = 0
    @State private var coreWorkingBytes: Int64 = 0
    @State private var busyMessage: String?
    @State private var confirmWipeSpace: Space?

    private var totalSpaceBytes: Int64 {
        spaceInfos.reduce(0) { $0 + $1.diskBytes }
    }

    private var totalAppBytes: Int64 {
        totalSpaceBytes + downloadsBytes + coreWorkingBytes
    }

    private static let cacheOnlyTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeOfflineWebApplicationCache,
        WKWebsiteDataTypeFetchCache,
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                overviewCard
                tempCacheCard
                perSpaceSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("缓存管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshStats() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading || busyMessage != nil)
            }
        }
        .task {
            await refreshStats()
        }
        .alert("彻底清空「\(confirmWipeSpace?.name ?? "")」？", isPresented: Binding(
            get: { confirmWipeSpace != nil },
            set: { if !$0 { confirmWipeSpace = nil } }
        )) {
            Button("清空（将退出当前 AI 账号）", role: .destructive) {
                if let target = confirmWipeSpace {
                    confirmWipeSpace = nil
                    Task { await wipeAllData(for: target) }
                }
            }
            Button("取消", role: .cancel) { confirmWipeSpace = nil }
        } message: {
            Text("该操作会删除此空间的 Cookie、本地存储与登录态；如果只想释放空间，建议使用「仅清缓存」。")
        }
    }

    // MARK: - 顶部应用总览卡片

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("应用总缓存与数据")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(Self.formatBytes(totalAppBytes))
                        .font(.system(.title, design: .rounded).weight(.bold))
                        .monospacedDigit()
                }
                Spacer()
                if loading || busyMessage != nil {
                    ProgressView()
                } else {
                    Image(systemName: "internaldrive.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                        .padding(10)
                        .background(Color.accentColor.opacity(0.12), in: Circle())
                }
            }

            if let busyMessage {
                Text(busyMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // 分段占比条
            GeometryReader { geo in
                let total = max(totalAppBytes, 1)
                let spaceRatio = CGFloat(totalSpaceBytes) / CGFloat(total)
                let dlRatio = CGFloat(downloadsBytes) / CGFloat(total)
                let coreRatio = CGFloat(coreWorkingBytes) / CGFloat(total)
                HStack(spacing: 2) {
                    if totalSpaceBytes > 0 {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.blue)
                            .frame(width: max(6, geo.size.width * spaceRatio))
                    }
                    if downloadsBytes > 0 {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.orange)
                            .frame(width: max(6, geo.size.width * dlRatio))
                    }
                    if coreWorkingBytes > 0 {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.purple)
                            .frame(width: max(6, geo.size.width * coreRatio))
                    }
                    if totalAppBytes == 0 {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.2))
                    }
                }
            }
            .frame(height: 8)
            .clipShape(Capsule())

            HStack(spacing: 14) {
                legendDot(color: .blue, title: "空间数据", value: Self.formatBytes(totalSpaceBytes))
                legendDot(color: .orange, title: "下载临时", value: Self.formatBytes(downloadsBytes))
                legendDot(color: .purple, title: "内核缓存", value: Self.formatBytes(coreWorkingBytes))
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 全局临时缓存清理卡片

    private var tempCacheCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("一键释放安全空间（不退出任何账号）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button {
                    Task { await clearAllSpacesWebCacheOnly() }
                } label: {
                    Label("清理全部网页缓存", systemImage: "sparkles")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(busyMessage != nil || store.spaces.isEmpty)

                Button {
                    Task { await clearTemporaryCaches() }
                } label: {
                    Label("清临时文件", systemImage: "trash")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(busyMessage != nil || (downloadsBytes + coreWorkingBytes == 0))
            }

            Text("每个空间各自维护独立的 WebKit 网页缓存以确保零串号，长期使用 AI 网页会自然累计 100MB+ 磁盘缓存；「清理全部网页缓存」仅清理图片、脚本与磁盘缓存，Cookie 与 AI 登录态完整保留。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 分空间独立缓存列表

    private var perSpaceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("各空间独立缓存（\(spaceInfos.count) 个空间）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            if spaceInfos.isEmpty && !loading {
                Text("暂无空间，新建空间后可在此查看独立存储占用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else {
                ForEach(spaceInfos) { info in
                    spaceRowCard(info)
                }
            }
        }
    }

    private func spaceRowCard(_ info: SpaceStorageInfo) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                SpaceAvatarView(space: info.space, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(info.space.name)
                            .font(.subheadline.weight(.semibold))
                        Text(info.space.ai.label)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Text("\(info.recordCount) 项站点记录 · 磁盘占用 \(Self.formatBytes(info.diskBytes))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(Self.formatBytes(info.diskBytes))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    Task { await clearWebCacheOnly(for: info.space) }
                } label: {
                    Label("仅清缓存（保登录）", systemImage: "paintbrush")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busyMessage != nil)

                Button(role: .destructive) {
                    confirmWipeSpace = info.space
                } label: {
                    Label("重置会话", systemImage: "xmark.bin")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(busyMessage != nil)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func legendDot(color: Color, title: String, value: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.caption.monospacedDigit().weight(.medium))
            }
        }
    }

    // MARK: - 数据统计与清理动作

    private func refreshStats() async {
        loading = true
        let spaces = store.spaces
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        let dlDir = tmpDir.appendingPathComponent("KairoDownloads", isDirectory: true)
        let libboxTmp = tmpDir.appendingPathComponent("Libbox", isDirectory: true)
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let libboxWork = appSupport?.appendingPathComponent("Libbox/Working", isDirectory: true)
        let libraryDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first

        let (dlSize, workSize, diskMap) = await Task.detached(priority: .utility) {
            let dl = Self.directorySize(at: dlDir)
            var work = Self.directorySize(at: libboxTmp)
            if let libboxWork { work += Self.directorySize(at: libboxWork) }
            var map: [UUID: Int64] = [:]
            for s in spaces {
                map[s.id] = Self.estimateSpaceDiskBytes(uuid: s.dataStoreID, libraryDir: libraryDir)
            }
            return (dl, work, map)
        }.value

        var results: [SpaceStorageInfo] = []
        for s in spaces {
            let ds = WKWebsiteDataStore(forIdentifier: s.dataStoreID)
            let records = await Self.fetchRecords(in: ds)
            let disk = diskMap[s.id] ?? 0
            results.append(SpaceStorageInfo(
                space: s,
                diskBytes: disk,
                cacheBytes: disk,
                recordCount: records.count
            ))
        }
        downloadsBytes = dlSize
        coreWorkingBytes = workSize
        spaceInfos = results.sorted { $0.diskBytes > $1.diskBytes }
        loading = false
    }

    private func clearWebCacheOnly(for space: Space) async {
        busyMessage = "正在清理「\(space.name)」网页缓存…"
        let ds = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        await Self.removeData(ofTypes: Self.cacheOnlyTypes, in: ds)
        busyMessage = nil
        await refreshStats()
    }

    private func clearAllSpacesWebCacheOnly() async {
        busyMessage = "正在清理全部空间网页缓存…"
        for s in store.spaces {
            let ds = WKWebsiteDataStore(forIdentifier: s.dataStoreID)
            await Self.removeData(ofTypes: Self.cacheOnlyTypes, in: ds)
        }
        busyMessage = nil
        await refreshStats()
    }

    private func wipeAllData(for space: Space) async {
        busyMessage = "正在重置「\(space.name)」会话数据…"
        await store.wipeSpaceData(space)
        busyMessage = nil
        await refreshStats()
    }

    private func clearTemporaryCaches() async {
        busyMessage = "正在清理临时下载与内核缓存…"
        let fm = FileManager.default
        let dlDir = fm.temporaryDirectory.appendingPathComponent("KairoDownloads", isDirectory: true)
        try? fm.removeItem(at: dlDir)
        let libboxTmp = fm.temporaryDirectory.appendingPathComponent("Libbox", isDirectory: true)
        try? fm.removeItem(at: libboxTmp)
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let testDB = appSupport.appendingPathComponent("Libbox/Working/cache-test.db")
            try? fm.removeItem(at: testDB)
        }
        busyMessage = nil
        await refreshStats()
    }

    private static func fetchRecords(in dataStore: WKWebsiteDataStore) async -> [WKWebsiteDataRecord] {
        await withCheckedContinuation { cont in
            dataStore.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
                cont.resume(returning: records)
            }
        }
    }

    private static func removeData(ofTypes types: Set<String>, in dataStore: WKWebsiteDataStore) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            dataStore.removeData(ofTypes: types, modifiedSince: Date.distantPast) {
                cont.resume()
            }
        }
    }

    nonisolated private static func estimateSpaceDiskBytes(uuid: UUID, libraryDir: URL?) -> Int64 {
        guard let libraryDir else { return 0 }
        let target = uuid.uuidString.lowercased()
        let fm = FileManager.default
        let candidates = [
            libraryDir.appendingPathComponent("WebKit/WebsiteData", isDirectory: true),
            libraryDir.appendingPathComponent("Caches", isDirectory: true),
        ]
        var total: Int64 = 0
        for base in candidates {
            guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.lastPathComponent.lowercased().contains(target) {
                total += directorySize(at: item)
            }
        }
        return total
    }

    nonisolated private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.zeroPadsFractionDigits = false
        return bytes == 0 ? "0 KB" : formatter.string(fromByteCount: bytes)
    }
}
