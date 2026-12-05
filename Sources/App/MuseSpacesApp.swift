import SwiftUI
import LocalAuthentication

enum BiometricKind: String, Sendable {
    case faceID = "Face ID"
    case touchID = "Touch ID"
    case opticID = "Optic ID"
    case none = "无生物识别"
}

struct AuthCapabilityStatus: Sendable, Equatable {
    let biometryAvailable: Bool
    let devicePasscodeAvailable: Bool
    let biometryKind: BiometricKind
    let detail: String
}

protocol AuthPolicyEvaluating: Sendable {
    func capabilityStatus() -> AuthCapabilityStatus
    func canEvaluateDeviceOwnerAuth() -> (available: Bool, errorMessage: String?)
    func evaluateDeviceOwnerAuth(reason: String) async -> (success: Bool, errorCode: Int?, errorMessage: String?)
}

struct SystemAuthEvaluator: AuthPolicyEvaluating {
    func capabilityStatus() -> AuthCapabilityStatus {
        let bioCtx = LAContext()
        var bioErr: NSError?
        let bioOK = bioCtx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioErr)
        let kind: BiometricKind = {
            switch bioCtx.biometryType {
            case .faceID: return .faceID
            case .touchID: return .touchID
            case .opticID: return .opticID
            default: return .none
            }
        }()

        let passCtx = LAContext()
        var passErr: NSError?
        let passOK = passCtx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &passErr)

        let detail: String
        if bioOK {
            detail = "\(kind.rawValue) 可用（优先生物识别，必要时回退设备密码）"
        } else if let nsErr = bioErr {
            let reason = nsErr.localizedDescription
            detail = passOK ? "\(kind.rawValue) 暂不可用（\(reason)），已启用设备密码回退" : "设备认证不可用（\(reason)）"
        } else {
            detail = passOK ? "仅设备密码可用" : (passErr?.localizedDescription ?? "设备未设置生物识别或密码")
        }

        return AuthCapabilityStatus(
            biometryAvailable: bioOK,
            devicePasscodeAvailable: passOK,
            biometryKind: kind,
            detail: detail
        )
    }

    func canEvaluateDeviceOwnerAuth() -> (available: Bool, errorMessage: String?) {
        let bioCtx = LAContext()
        var bioErr: NSError?
        if bioCtx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioErr) {
            return (true, nil)
        }
        let passCtx = LAContext()
        var passErr: NSError?
        if passCtx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &passErr) {
            return (true, nil)
        }
        return (false, passErr?.localizedDescription ?? bioErr?.localizedDescription)
    }

    func evaluateDeviceOwnerAuth(reason: String) async -> (success: Bool, errorCode: Int?, errorMessage: String?) {
        let bioCtx = LAContext()
        bioCtx.localizedFallbackTitle = "使用设备密码"
        var bioCheckErr: NSError?

        // 1. 优先使用 Face ID / 生物识别认证，不一开始就只走设备密码
        if bioCtx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioCheckErr) {
            let bioResult: (success: Bool, errorCode: Int?, errorMessage: String?) = await withCheckedContinuation { cont in
                bioCtx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, error in
                    let nsErr = error as NSError?
                    cont.resume(returning: (success, nsErr?.code, nsErr?.localizedDescription))
                }
            }
            if bioResult.success {
                return bioResult
            }
            // 用户主动取消或系统取消：绝不回退密码、绝不放行
            let cancelCodes: Set<Int> = [
                LAError.userCancel.rawValue,
                LAError.appCancel.rawValue,
                LAError.systemCancel.rawValue
            ]
            if let code = bioResult.errorCode, cancelCodes.contains(code) {
                return bioResult
            }
            // 仅当用户明确点击“使用设备密码”或生物识别被锁定时，才回退系统设备密码
            let fallbackCodes: Set<Int> = [
                LAError.userFallback.rawValue,
                LAError.biometryLockout.rawValue
            ]
            if let code = bioResult.errorCode, !fallbackCodes.contains(code) {
                return bioResult
            }
        } else if let nsErr = bioCheckErr {
            let allowFallback: Set<Int> = [
                LAError.biometryNotAvailable.rawValue,
                LAError.biometryNotEnrolled.rawValue,
                LAError.biometryLockout.rawValue
            ]
            if !allowFallback.contains(nsErr.code) {
                return (false, nsErr.code, nsErr.localizedDescription)
            }
        }

        // 2. 仅在 Face ID 不可用、未录入、被锁定或用户主动选择回退时，使用系统设备密码
        let passCtx = LAContext()
        var passCheckErr: NSError?
        guard passCtx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &passCheckErr) else {
            return (false, passCheckErr?.code, passCheckErr?.localizedDescription ?? "设备密码认证不可用")
        }
        return await withCheckedContinuation { cont in
            passCtx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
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
    private var lastUnavailableAt: Date?

    init(faceIDLockEnabled: Bool, evaluator: AuthPolicyEvaluating = SystemAuthEvaluator()) {
        self.isUnlocked = !faceIDLockEnabled
        self.evaluator = evaluator
    }

    func capabilityStatus() -> AuthCapabilityStatus {
        evaluator.capabilityStatus()
    }

    func verifyIdentityNow(reason: String = "验证面容 ID 与设备认证") async -> (success: Bool, message: String?) {
        let availability = evaluator.canEvaluateDeviceOwnerAuth()
        guard availability.available else {
            return (false, availability.errorMessage ?? "设备身份验证不可用")
        }
        let result = await evaluator.evaluateDeviceOwnerAuth(reason: reason)
        return (result.success, result.errorMessage)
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
            // Fail-Closed：设备不支持生物识别且未配置设备密码时，绝不静默解锁；并对冷启动双重回调去重计数。
            isUnlocked = false
            let now = Date()
            if lastUnavailableAt == nil || now.timeIntervalSince(lastUnavailableAt!) >= 1.0 {
                failedAttempts += 1
            }
            lastUnavailableAt = now
            lockErrorMessage = availability.errorMessage ?? "设备身份验证不可用，请在系统设置中启用面容 ID 或设备密码。"
            return
        }

        CrashTrace.log("AppLock.authenticate start")
        isAuthenticating = true
        let result = await evaluator.evaluateDeviceOwnerAuth(reason: "使用面容 ID 解锁 Kairo")
        isAuthenticating = false
        CrashTrace.log("AppLock.authenticate done success=\(result.success) code=\(result.errorCode.map(String.init) ?? "nil")")

        if result.success {
            isUnlocked = true
            lockErrorMessage = nil
            failedAttempts = 0
            RuntimeAuditLog.shared.record(module: "AppLock", status: .ok, detail: "认证通过，应用已解锁")
        } else {
            isUnlocked = false
            failedAttempts += 1
            if result.errorCode == LAError.userCancel.rawValue
                || result.errorCode == LAError.appCancel.rawValue
                || result.errorCode == LAError.systemCancel.rawValue {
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
    @State private var hasUnlockedOnce: Bool

    init() {
        let locked = UserDefaults.standard.bool(forKey: "faceIDLock")
        _lockController = StateObject(wrappedValue: AppLockController(faceIDLockEnabled: locked))
        _hasUnlockedOnce = State(initialValue: !locked)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                if hasUnlockedOnce || !faceIDLock || lockController.isUnlocked {
                    ContentView()
                        .environmentObject(store)
                        .environmentObject(subscriptionStore)
                        .environmentObject(speedTestStore)
                        .environmentObject(lockController)
                        .allowsHitTesting(!faceIDLock || lockController.isUnlocked)
                        .accessibilityHidden(faceIDLock && !lockController.isUnlocked)
                        .task { await subscriptionStore.refreshAllIfNeeded() }
                }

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
                } else if faceIDLock && scenePhase != .active {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .ignoresSafeArea()
                        .overlay {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 44, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                }
            }
            .onAppear {
                RuntimeAuditLog.shared.record(
                    module: "AppLaunch",
                    status: (store.persistenceError == nil && subscriptionStore.persistenceError == nil) ? .ok : .error,
                    detail: "spaces=\(store.spaces.count), subs=\(subscriptionStore.subscriptions.count), faceIDLock=\(faceIDLock)"
                )
                _ = store.refreshExternalVPNCheck()
                if faceIDLock && !lockController.isUnlocked {
                    RuntimeAuditLog.shared.record(module: "AppLock", status: .inactive, detail: "等待身份验证解锁后挂载主界面")
                    Task { await lockController.authenticate(faceIDLockEnabled: faceIDLock) }
                }
            }
            .onChange(of: lockController.isUnlocked) { _, unlocked in
                if unlocked { hasUnlockedOnce = true }
            }
            .onChange(of: faceIDLock) { _, newValue in
                if !newValue { hasUnlockedOnce = true }
                lockController.syncLockPreference(newValue)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    _ = store.refreshExternalVPNCheck()
                }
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
                Image(systemName: "faceid")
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
                        Text("使用面容 ID 解锁")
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
