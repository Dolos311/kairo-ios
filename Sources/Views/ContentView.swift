import SwiftUI

/// 主界面：一个空间就是一个完整浏览器，切换空间就是换一个人。
///
/// 悬浮头像按钮由 `DraggableSpaceOrb`（UIKit `UIButton.Configuration.glass()` + `UIPanGestureRecognizer`）实现：
/// - 拖动时直接通过 CoreAnimation 位移并取消菜单高亮，彻底无残影；
/// - 点按或长按上下滑动即选 iOS 26 原生系统级液态玻璃菜单；
/// - 菜单顶部显示当前空间延迟彩点、速度、国旗与节点名，点击进入「IP 纯净度与 VPN 控制」新面板。
struct ContentView: View {
    @EnvironmentObject private var store: SpaceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore
    @StateObject private var browserState = BrowserState()

    @State private var showSettings = false
    @State private var showCreateSpace = false
    @State private var showSecurityCheck = false
    @State private var editingSpace: Space?

    @AppStorage("kairo.orbX") private var orbOffsetX: Double = 0
    @AppStorage("kairo.orbY") private var orbOffsetY: Double = 56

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
                    let clampedX = min(max(CGFloat(orbOffsetX), -maxLeft), 0)
                    let clampedY = min(max(CGFloat(orbOffsetY), 8), maxBottom)
                    let currentNode = resolveNode(for: space)

                    VStack {
                        HStack {
                            Spacer()
                            DraggableSpaceOrb(
                                activeSpace: space,
                                spaces: store.spaces,
                                speedResults: speedTestStore.results,
                                currentNode: currentNode,
                                hasSessionIssue: browserState.sessionIssue != nil,
                                maxLeft: maxLeft,
                                maxBottom: maxBottom,
                                offsetX: $orbOffsetX,
                                offsetY: $orbOffsetY,
                                onOpenSecurityAndVPN: { showSecurityCheck = true },
                                onWipeAndRelogin: {
                                    Task {
                                        await store.wipeSpaceData(space)
                                        browserState.sessionIssue = nil
                                        browserState.load(urlString: space.homepageURL)
                                    }
                                },
                                onSwitchSpace: { target in store.switchTo(target) },
                                onCreateSpace: { showCreateSpace = true },
                                onOpenSettings: { showSettings = true }
                            )
                            .frame(width: 44, height: 44)
                            .offset(x: clampedX, y: clampedY)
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
                .environmentObject(speedTestStore)
                .environmentObject(browserState)
            }
        }
    }

    private func resolveNode(for space: Space) -> ProxyNode? {
        guard let subID = UUID(uuidString: space.proxy.subscriptionID ?? ""),
              let label = space.proxy.nodeLabel else { return nil }
        return subscriptionStore.node(subscriptionID: subID, label: label)
    }
}
