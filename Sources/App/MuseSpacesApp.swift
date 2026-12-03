import SwiftUI
import LocalAuthentication

protocol AuthPolicyEvaluating: Sendable {
    func canEvaluateDeviceOwnerAuth() -> (available: Bool, errorMessage: String?)
    func evaluateDeviceOwnerAuth(reason: String) async -> (success: Bool, errorCode: Int?, errorMessage: String?)
}

struct SystemAuthEvaluator: AuthPolicyEvaluating {
    func canEvaluateDeviceOwnerAuth() -> (available: Bool, errorMessage: String?) {
        let context = LAContext()
        context.localizedFallbackTitle = "使用设备密码"
        var error: NSError?
        let ok = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        return (ok, error?.localizedDescription)
    }

    func evaluateDeviceOwnerAuth(reason: String) async -> (success: Bool, errorCode: Int?, errorMessage: String?) {
        let context = LAContext()
        context.localizedFallbackTitle = "使用设备密码"
        return await withCheckedContinuation { cont in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
                let nsErr = error as NSError?
                cont.resume(returning: (success, nsErr?.code, nsErr?.localizedDescription))
            }
        }
    }
}

/// Fail-Closed 应用锁控制器：开启应用锁后，任何验证失败、用户取消、设备认证不可用或系统错误均保持锁定。
@MainActor
final class AppLockController: ObservableObject {
    @Published private(set) var isUnlocked: Bool
    @Published private(set) var isAuthenticating = false
    @Published private(set) var lockErrorMessage: String?
    @Published private(set) var failedAttempts = 0

    private let evaluator: AuthPolicyEvaluating

    init(faceIDLockEnabled: Bool, evaluator: AuthPolicyEvaluating = SystemAuthEvaluator()) {
        self.isUnlocked = !faceIDLockEnabled
        self.evaluator = evaluator
    }

    func syncLockPreference(_ enabled: Bool) {
        if !enabled {
            isUnlocked = true
            isAuthenticating = false
            lockErrorMessage = nil
            failedAttempts = 0
        } else if isUnlocked {
            // 用户主动开启应用锁时立即要求后续验证，不保留旧解锁状态在后台放行。
            lockErrorMessage = nil
        }
    }

    func handleScenePhase(_ phase: ScenePhase, faceIDLockEnabled: Bool) {
        guard faceIDLockEnabled else {
            isUnlocked = true
            return
        }
        if phase == .background {
            isUnlocked = false
            lockErrorMessage = nil
        } else if phase == .active && !isUnlocked {
            Task { await authenticate(faceIDLockEnabled: faceIDLockEnabled) }
        }
    }

    func authenticate(faceIDLockEnabled: Bool) async {
        guard faceIDLockEnabled else {
            isUnlocked = true
            lockErrorMessage = nil
            return
        }
        guard !isAuthenticating, !isUnlocked else { return }

        let availability = evaluator.canEvaluateDeviceOwnerAuth()
        guard availability.available else {
            // Fail-Closed：设备不支持生物识别且未配置设备密码时，绝不静默解锁。
            isUnlocked = false
            failedAttempts += 1
            lockErrorMessage = availability.errorMessage ?? "设备身份验证不可用，请在系统设置中启用面容 ID 或设备密码。"
            return
        }

        isAuthenticating = true
        let result = await evaluator.evaluateDeviceOwnerAuth(reason: "验证身份以解锁 Kairo")
        isAuthenticating = false

        if result.success {
            isUnlocked = true
            lockErrorMessage = nil
            failedAttempts = 0
        } else {
            isUnlocked = false
            failedAttempts += 1
            if result.errorCode == LAError.userCancel.rawValue || result.errorCode == LAError.appCancel.rawValue {
                lockErrorMessage = "已取消身份验证，应用保持锁定。"
            } else if result.errorCode == LAError.biometryLockout.rawValue {
                lockErrorMessage = "面容 ID 尝试次数过多，请点击重试并输入设备密码。"
            } else {
                lockErrorMessage = result.errorMessage ?? "身份验证未通过，请重试。"
            }
        }
    }
}

/// Muse Spaces — iOS 26+, Liquid Glass.
/// One Space = one person = one isolated AI browser.
@main
struct MuseSpacesApp: App {
    @StateObject private var store = SpaceStore()
    @StateObject private var subscriptionStore = SubscriptionStore()
    @StateObject private var speedTestStore = SpeedTestStore()
    @StateObject private var lockController: AppLockController

    @AppStorage("faceIDLock") private var faceIDLock = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let locked = UserDefaults.standard.bool(forKey: "faceIDLock")
        _lockController = StateObject(wrappedValue: AppLockController(faceIDLockEnabled: locked))
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView()
                    .environmentObject(store)
                    .environmentObject(subscriptionStore)
                    .environmentObject(speedTestStore)
                    .task { await subscriptionStore.refreshAllIfNeeded() }

                if faceIDLock && !lockController.isUnlocked {
                    LockOverlayView(
                        errorMessage: lockController.lockErrorMessage,
                        isAuthenticating: lockController.isAuthenticating,
                        failedAttempts: lockController.failedAttempts,
                        onUnlock: {
                            Task { await lockController.authenticate(faceIDLockEnabled: faceIDLock) }
                        }
                    )
                    .transition(.opacity)
                }
            }
            .onAppear {
                if faceIDLock && !lockController.isUnlocked {
                    Task { await lockController.authenticate(faceIDLockEnabled: faceIDLock) }
                }
            }
            .onChange(of: faceIDLock) { _, newValue in
                lockController.syncLockPreference(newValue)
            }
            .onChange(of: scenePhase) { _, newPhase in
                lockController.handleScenePhase(newPhase, faceIDLockEnabled: faceIDLock)
            }
        }
    }
}

private struct LockOverlayView: View {
    let errorMessage: String?
    let isAuthenticating: Bool
    let failedAttempts: Int
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 44, weight: .medium))
                Text("Kairo 已锁定")
                    .font(.headline)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
                if failedAttempts > 1 {
                    Text("连续验证失败 \(failedAttempts) 次")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(action: onUnlock) {
                    if isAuthenticating {
                        ProgressView()
                    } else {
                        Text("验证解锁")
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(isAuthenticating)
            }
            .padding(28)
            .frame(maxWidth: 320)
            .liquidGlassBar()
        }
    }
}
