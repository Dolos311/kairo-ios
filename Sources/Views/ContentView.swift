import SwiftUI

/// 主界面：一个空间就是一个完整浏览器，切换空间就是换一个人。
/// 没有标签栏，没有群聊，没有底部栏。
///
/// 所有功能都在右上角：当前空间的头像是一整块液态玻璃，
/// 长按它（点按也行）弹出玻璃菜单。菜单里主要放当前空间的事
/// （编辑这个空间、浏览器操作、换节点、安全检测、清除数据），
/// 再往下是切换空间和设置（v0.3.13 以前菜单把所有订阅的节点
/// 全摊开，太长了；现在只展开当前节点所在的订阅）。
/// 菜单本身也是一块浮在网页内容之上的玻璃——玻璃必须浮在内容上
/// 才看得出折射和高光，贴在纯色背景上是看不见的。
/// 设置里是全部主功能：新建 / 编辑空间、导入代理订阅。
/// 离线时头像也留着（菜单里的代理开关就是回来的路），
/// 离线页上还有“重新打开代理”——关了代理不用去设置里绕一圈。
struct ContentView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @StateObject private var browserState = BrowserState()

    @State private var menuOpen = false
    @State private var showSettings = false
    @State private var showCreateSpace = false
    @State private var showSecurityCheck = false
    /// 正在编辑的空间（菜单 → 当前空间 → 编辑）：sheet(item:) 弹出编辑页。
    @State private var editingSpace: Space?
    @AppStorage("kairo.orbX") private var orbOffsetX: Double = 0
    @AppStorage("kairo.orbY") private var orbOffsetY: Double = 56
    @GestureState private var dragTranslation: CGSize = .zero
    @Namespace private var glassNamespace

    var body: some View {
        ZStack {
            if let space = store.activeSpace {
                BrowserView(space: space, browserState: browserState,
                            onSettings: { showSettings = true })
                    .id(space.id)
            } else {
                // 一个空间都没有：左上角设置按钮 + 中间新建空间，
                // 新用户进来不能什么按钮都没有。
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

            if menuOpen {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { menuOpen = false }
            }

            // 可拖动换位的原生 iOS 26 Liquid Glass 头像按钮（点按或长按展开菜单，拖动避让任意 AI 网站按钮）。
            if let space = store.activeSpace {
                GeometryReader { geo in
                    let maxLeft = max(0, geo.size.width - 68)
                    let maxBottom = max(56, geo.size.height - 64)
                    let clampedX = min(max(CGFloat(orbOffsetX) + dragTranslation.width, -maxLeft), 0)
                    let clampedY = min(max(CGFloat(orbOffsetY) + dragTranslation.height, 8), maxBottom)

                    VStack(alignment: .trailing, spacing: 10) {
                        LiquidGlassGroup(spacing: 12) {
                            VStack(alignment: .trailing, spacing: 10) {
                                if !menuOpen {
                                    Button {
                                        menuOpen = true
                                    } label: {
                                        SpaceAvatarView(space: space, size: 30)
                                            .frame(width: 44, height: 44)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .liquidGlassCircle()
                                    .glassEffectID("spaceHub-\(space.id.uuidString)", in: glassNamespace)
                                    .onLongPressGesture(minimumDuration: 0.35) {
                                        menuOpen = true
                                    }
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
                                    .accessibilityLabel("当前空间：\(space.name)，点按或长按打开菜单，拖动换位置")
                                } else {
                                    SpaceMenuView(
                                        onClose: { menuOpen = false },
                                        onOpenSettings: { menuOpen = false; showSettings = true },
                                        onCreateSpace: { menuOpen = false; showCreateSpace = true },
                                        onEditSpace: { menuOpen = false; editingSpace = store.activeSpace },
                                        onSecurityCheck: { menuOpen = false; showSecurityCheck = true }
                                    )
                                    .glassEffectID("spaceHub-\(space.id.uuidString)", in: glassNamespace)
                                    .padding(.top, 56)
                                }
                            }
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 12)
                }
                .ignoresSafeArea(.keyboard)
                .onChange(of: store.activeSpaceID) { _, _ in
                    menuOpen = false
                }
            }
        }
        // 菜单和设置都要用 browserState（切换代理后刷新网页），
        // 挂在整层 ZStack 上，子视图和弹窗都能拿到。
        .environmentObject(browserState)
        .animation(.spring(response: 0.34, dampingFraction: 0.84), value: menuOpen)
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
                SecurityCheckView(space: space)
            }
        }
    }
}
