import SwiftUI
import UIKit

/// 主界面：一个空间就是一个完整浏览器，切换空间就是换一个人。
///
/// 悬浮头像按钮使用 SwiftUI 原生 `Menu` + `.glassEffect(.regular, in: .circle)`：
/// - 不叠加 `.interactive()` 形变缓冲且拖动期间禁用动画事务，实现跟手实时拖动且无残影；
/// - 点按或长按上下滑动呼出 iOS 26 原生系统级液态玻璃菜单；
/// - 菜单顶部极简展示「延迟彩点 · 节点延迟 · 真实代理国旗与国家 ›」，切换空间保留自定义头像与前置勾选。
private struct FloatingOrbSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = CGSize(width: 64, height: 34)
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct ContentView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore
    @EnvironmentObject private var lockController: AppLockController
    @StateObject private var browserState = BrowserState()

    @State private var showSettings = false
    @State private var showCreateSpace = false
    @State private var showSecurityCheck = false
    @State private var editingSpace: Space?
    @State private var dismissedVPNSignature: String?

    @AppStorage("kairo.orbX") private var orbOffsetX: Double = 0
    @AppStorage("kairo.orbY") private var orbOffsetY: Double = 56
    @GestureState private var dragTranslation: CGSize = .zero
    @State private var orbSize: CGSize = CGSize(width: 64, height: 34)

    var body: some View {
        ZStack {
            if let space = store.activeSpace {
                BrowserView(space: space, browserState: browserState,
                            onSettings: { showSettings = true })
                    .id(space.id)
            } else {
                ZStack {
                    VStack {
                        HStack {
                            SettingsGearButton(action: { showSettings = true })
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    ContentUnavailableView {
                        Label("没有空间", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("新建一个空间，登录 AI 账号就能用。")
                    } actions: {
                        Button("新建空间") { showCreateSpace = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            if let space = store.activeSpace {
                GeometryReader { geo in
                    let clampedX = FloatingOrbLayout.horizontalOffset(
                        CGFloat(orbOffsetX) + dragTranslation.width,
                        containerWidth: geo.size.width,
                        orbWidth: orbSize.width,
                        inset: 4
                    )
                    let clampedY = FloatingOrbLayout.verticalOffset(
                        CGFloat(orbOffsetY) + dragTranslation.height,
                        containerHeight: geo.size.height,
                        orbHeight: orbSize.height,
                        inset: 4
                    )
                    let currentNode = resolveNode(for: space)
                    let status = statusSummary(for: space, node: currentNode)

                    Menu {
                        Button {
                            showSecurityCheck = true
                        } label: {
                            Label {
                                Text("\(status.title)  ›")
                            } icon: {
                                Image(uiImage: Self.renderDotImage(color: status.color))
                            }
                        }

                        if let email = space.accountEmail, !email.isEmpty {
                            Text("\(space.ai.label) · \(email)")
                        }

                        if browserState.canGoBack {
                            Section("网页导航") {
                                Button {
                                    browserState.goBack()
                                } label: {
                                    Label("返回上一页", systemImage: "chevron.backward")
                                }
                                Button {
                                    browserState.load(urlString: space.homepageURL)
                                } label: {
                                    Label("回到空间首页", systemImage: "house")
                                }
                            }
                        }

                        Menu {
                            ForEach([80, 90, 100, 110, 125], id: \.self) { pct in
                                Button {
                                    store.updateWebZoom(pct, for: space.id)
                                } label: {
                                    if (space.webZoomPercent ?? 100) == pct {
                                        Label("\(pct)%", systemImage: "checkmark")
                                    } else {
                                        Text("\(pct)%")
                                    }
                                }
                            }
                        } label: {
                            Label("网页缩放：\(space.webZoomPercent ?? 100)%", systemImage: "textformat.size")
                        }

                        if browserState.sessionIssue != nil {
                            Button(role: .destructive) {
                                Task {
                                    await store.wipeSpaceData(space)
                                    browserState.sessionIssue = nil
                                    browserState.load(urlString: space.homepageURL)
                                }
                            } label: {
                                Label("一键清理会话并重登", systemImage: "exclamationmark.triangle")
                            }
                        }

                        if store.spaces.count > 1 {
                            Section("切换空间") {
                                ForEach(store.spaces) { item in
                                    Toggle(isOn: Binding(
                                        get: { item.id == store.activeSpaceID },
                                        set: { _ in
                                            guard item.id != store.activeSpaceID else { return }
                                            browserState.prepareForSpaceSwitch(homepageURL: item.homepageURL)
                                            store.switchTo(item)
                                        }
                                    )) {
                                        Label {
                                            Text(item.name)
                                        } icon: {
                                            Image(uiImage: Self.renderAvatarImage(for: item, size: 24))
                                        }
                                    }
                                }
                            }
                        }

                        Divider()
                        Button {
                            showCreateSpace = true
                        } label: {
                            Label("新建空间", systemImage: "plus")
                        }
                        Button {
                            showSettings = true
                        } label: {
                            Label("设置", systemImage: "gearshape")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            SpaceAvatarView(space: space, size: 22)
                            Text(space.name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .padding(.leading, 5)
                        .padding(.trailing, 10)
                        .frame(height: 34)
                        .fixedSize()
                        .glassEffect(.regular, in: .capsule)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .menuOrder(.fixed)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: FloatingOrbSizePreferenceKey.self, value: proxy.size)
                        }
                    }
                    // 使用 simultaneousGesture + 较大阈值，避免启动瞬间抢占 Menu 点按导致手势/菜单冲突闪退。
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 10, coordinateSpace: .named("orbArea"))
                            .updating($dragTranslation) { value, state, _ in
                                state = value.translation
                            }
                            .onEnded { value in
                                let nextX = FloatingOrbLayout.snappedHorizontalOffset(
                                    CGFloat(orbOffsetX) + value.translation.width,
                                    containerWidth: geo.size.width,
                                    orbWidth: orbSize.width,
                                    inset: 4
                                )
                                let nextY = FloatingOrbLayout.verticalOffset(
                                    CGFloat(orbOffsetY) + value.translation.height,
                                    containerHeight: geo.size.height,
                                    orbHeight: orbSize.height,
                                    inset: 4
                                )
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                    orbOffsetX = Double(nextX)
                                    orbOffsetY = Double(nextY)
                                }
                            }
                    )
                    .position(
                        x: geo.size.width - 4 - orbSize.width / 2 + clampedX,
                        y: 4 + orbSize.height / 2 + clampedY
                    )
                    .transaction { transaction in
                        if dragTranslation != .zero { transaction.animation = nil }
                    }
                    .accessibilityLabel("当前空间：\(space.name)，点按打开菜单，拖动移动位置")
                    .onPreferenceChange(FloatingOrbSizePreferenceKey.self) { size in
                        guard size.width > 0, size.height > 0 else { return }
                        orbSize = size
                        orbOffsetX = Double(FloatingOrbLayout.horizontalOffset(
                            CGFloat(orbOffsetX), containerWidth: geo.size.width, orbWidth: size.width, inset: 4
                        ))
                        orbOffsetY = Double(FloatingOrbLayout.verticalOffset(
                            CGFloat(orbOffsetY), containerHeight: geo.size.height, orbHeight: size.height, inset: 4
                        ))
                    }
                }
                .coordinateSpace(name: "orbArea")
                .ignoresSafeArea(.container, edges: .bottom)
                .ignoresSafeArea(.keyboard)
            }

            if store.externalVPNReport.state == .suspected {
                let sig = store.externalVPNReport.interfaces.joined(separator: ",") + "|" + store.externalVPNReport.evidence.joined(separator: ",")
                if dismissedVPNSignature != sig {
                    VStack {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("外部 VPN / 全局代理提示")
                                    .font(.caption.weight(.semibold))
                                Text(store.externalVPNReport.summary + "（注：iCloud 专用代理或系统切换残留也可能触发 utun）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                HStack(spacing: 12) {
                                    Button("查看体检") { showSecurityCheck = true }
                                        .font(.caption2.weight(.semibold))
                                    Button("重测") { _ = store.refreshExternalVPNCheck() }
                                        .font(.caption2)
                                    Button("知道了") { dismissedVPNSignature = sig }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 2)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .liquidGlassBar()
                        .padding(.horizontal, 12)
                        .padding(.top, 52)
                        Spacer()
                    }
                }
            }
        }
        .environmentObject(browserState)
        .task(id: "\(store.activeSpaceID?.uuidString ?? "none")-\(browserState.readyStages.exitVerified)") {
            guard let space = store.activeSpace,
                  browserState.readyStages.exitVerified else { return }
            let node = resolveNode(for: space)
            await speedTestStore.measureActiveProxyLatency(for: space, node: node)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(speedTestStore)
                .environmentObject(browserState)
                .environmentObject(lockController)
        }
        .sheet(isPresented: $showCreateSpace) {
            CreateSpaceView(existing: nil)
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(speedTestStore)
        }
        .sheet(item: $editingSpace) { space in
            CreateSpaceView(existing: space)
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(speedTestStore)
        }
        .sheet(isPresented: $showSecurityCheck) {
            if let space = store.activeSpace {
                SecurityCheckView(space: space, onEditSpace: {
                    editingSpace = space
                })
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(speedTestStore)
                .environmentObject(browserState)
                .environmentObject(lockController)
            }
        }
    }

    private func resolveNode(for space: Space) -> ProxyNode? {
        if let subID = UUID(uuidString: space.proxy.subscriptionID ?? ""),
           let label = space.proxy.nodeLabel,
           let live = subscriptionStore.node(subscriptionID: subID, label: label) {
            return live
        }
        return space.lastAppliedNode
    }

    private func statusSummary(for space: Space, node: ProxyNode?) -> (color: UIColor, title: String) {
        guard space.proxyEnabled, space.proxy.kind != .none else {
            return (.systemRed, "已关闭代理")
        }
        let key = node?.id ?? space.id
        let speedText: String
        let dotColor: UIColor
        if let res = speedTestStore.results[key] {
            switch res {
            case .ms(let ms):
                speedText = "\(ms) ms"
                dotColor = ms < 300 ? .systemGreen : (ms <= 800 ? .systemYellow : .systemRed)
            case .testing:
                speedText = "-- ms"
                dotColor = .systemYellow
            case .failed:
                speedText = "超时"
                dotColor = .systemRed
            }
        } else if browserState.readyStages.canMountWebView {
            speedText = "-- ms"
            dotColor = .systemGray
        } else {
            speedText = "连接中"
            dotColor = .systemYellow
        }

        let cc = (space.pinnedExitCountry ?? space.proxy.country)?.uppercased()
        let flag = cc.map(Self.flagEmoji(for:)) ?? ""
        let countryName = cc.flatMap { Locale(identifier: "zh_CN").localizedString(forRegionCode: $0) } ?? (cc ?? "未知地区")
        let regionText = flag.isEmpty ? countryName : "\(flag) \(countryName)"
        return (dotColor, "\(speedText) · \(regionText)")
    }

    private static func flagEmoji(for code: String) -> String {
        guard code.count == 2 else { return "" }
        let base: UInt32 = 127397
        var scalars = String.UnicodeScalarView()
        for v in code.unicodeScalars {
            if let s = UnicodeScalar(base + v.value) { scalars.append(s) }
        }
        return String(scalars)
    }

    private static func renderAvatarImage(for space: Space, size: CGFloat) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: CGSize(width: size, height: size))
            UIBezierPath(ovalIn: rect).addClip()
            if let data = space.avatarImageData,
               let raw = UIImage(data: data),
               raw.size.width > 0,
               raw.size.height > 0 {
                let scale = max(size / raw.size.width, size / raw.size.height)
                let w = raw.size.width * scale
                let h = raw.size.height * scale
                raw.draw(in: CGRect(x: (size - w) / 2, y: (size - h) / 2, width: w, height: h))
            } else {
                UIColor.secondarySystemFill.setFill()
                ctx.fill(rect)
                let font = UIFont.systemFont(ofSize: size * 0.56)
                let attrs: [NSAttributedString.Key: Any] = [.font: font]
                let text = space.emoji as NSString
                let tSize = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: (size - tSize.width) / 2, y: (size - tSize.height) / 2), withAttributes: attrs)
            }
        }
        return img.withRenderingMode(.alwaysOriginal)
    }

    private static func renderDotImage(color: UIColor) -> UIImage {
        let size: CGFloat = 12
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let img = renderer.image { _ in
            color.setFill()
            UIBezierPath(ovalIn: CGRect(x: 1, y: 1, width: 10, height: 10)).fill()
        }
        return img.withRenderingMode(.alwaysOriginal)
    }
}
