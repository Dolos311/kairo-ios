import SwiftUI

/// 主界面：一个空间就是一个完整浏览器，切换空间就是换一个人。
///
/// 悬浮头像按钮使用系统原生 iOS 26 `Menu` + `.glassEffect(.regular.interactive(), in: .circle)`：
/// - 点按或长按自动以系统底层 Liquid Glass 弹出菜单，支持长按后上下滑动手指松手即选；
/// - 拖动时禁用隐式动画事务，彻底消除拖动残影；
/// - 点击当前空间条目进入「IP 纯净度、地址风险与 VPN 控制」面板（不直接跳编辑页）。
struct ContentView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @StateObject private var browserState = BrowserState()

    @State private var showSettings = false
    @State private var showCreateSpace = false
    @State private var showSecurityCheck = false
    @State private var editingSpace: Space?

    @AppStorage("kairo.orbX") private var orbOffsetX: Double = 0
    @AppStorage("kairo.orbY") private var orbOffsetY: Double = 56
    @GestureState private var dragTranslation: CGSize = .zero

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
                    let maxLeft = max(0, geo.size.width - 68)
                    let maxBottom = max(56, geo.size.height - 64)
                    let clampedX = min(max(CGFloat(orbOffsetX) + dragTranslation.width, -maxLeft), 0)
                    let clampedY = min(max(CGFloat(orbOffsetY) + dragTranslation.height, 8), maxBottom)

                    VStack {
                        HStack {
                            Spacer()
                            Menu {
                                // 1. 当前空间：点击进入 IP 纯净度、地址风险与 VPN 控制，不直接进编辑页
                                Button {
                                    showSecurityCheck = true
                                } label: {
                                    Label("\(space.name) · IP 纯净度与 VPN", systemImage: space.proxyEnabled ? "checkmark.shield" : "wifi.slash")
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

                                // 2. 切换空间
                                if store.spaces.count > 1 {
                                    Section("切换空间") {
                                        ForEach(store.spaces) { item in
                                            Button {
                                                store.switchTo(item)
                                            } label: {
                                                if item.id == store.activeSpaceID {
                                                    Label(item.name, systemImage: "checkmark")
                                                } else {
                                                    Text("\(item.emoji) \(item.name)")
                                                }
                                            }
                                        }
                                    }
                                }

                                Divider()

                                // 3. 新建空间与设置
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
                                SpaceAvatarView(space: space, size: 30)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Circle())
                            }
                            .menuOrder(.fixed)
                            .liquidGlassCircle()
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 10)
                                    .updating($dragTranslation) { value, state, _ in
                                        state = value.translation
                                    }
                                    .onEnded { value in
                                        orbOffsetX = Double(min(max(CGFloat(orbOffsetX) + value.translation.width, -maxLeft), 0))
                                        orbOffsetY = Double(min(max(CGFloat(orbOffsetY) + value.translation.height, 8), maxBottom))
                                    }
                            )
                            .offset(x: clampedX, y: clampedY)
                            .transaction { transaction in
                                // 拖动过程禁用动画插值，消除玻璃采样残影
                                if dragTranslation != .zero {
                                    transaction.animation = nil
                                }
                            }
                            .accessibilityLabel("当前空间：\(space.name)，点按或长按上下滑动选择，拖动换位置")
                        }
                        .padding(.trailing, 12)
                        Spacer()
                    }
                }
                .ignoresSafeArea(.keyboard)
            }
        }
        .environmentObject(browserState)
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(browserState)
        }
        .sheet(isPresented: $showCreateSpace) {
            CreateSpaceView(existing: nil)
                .environmentObject(store)
                .environmentObject(subscriptionStore)
        }
        .sheet(item: $editingSpace) { space in
            CreateSpaceView(existing: space)
                .environmentObject(store)
                .environmentObject(subscriptionStore)
        }
        .sheet(isPresented: $showSecurityCheck) {
            if let space = store.activeSpace {
                SecurityCheckView(space: space, onEditSpace: {
                    editingSpace = space
                })
                .environmentObject(store)
                .environmentObject(subscriptionStore)
                .environmentObject(browserState)
            }
        }
    }
}
