import LocalAuthentication
import SwiftUI

@MainActor
final class PrivacyLock: ObservableObject {
    @AppStorage("passport.biometricLock") var enabled = false
    @Published private(set) var isLocked = false
    @Published private(set) var authError: String?
    @Published private(set) var isAuthenticating = false

    private var lastUnlockUptime: TimeInterval = 0

    init() {
        isLocked = enabled
    }

    var biometricName: String {
        switch currentBiometryType() {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "设备密码"
        }
    }

    var biometricIcon: String {
        switch currentBiometryType() {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock.shield.fill"
        }
    }

    func lockIfNeeded() {
        guard enabled else {
            isLocked = false
            return
        }
        // Prevent re-locking while the system biometric prompt is active or just dismissed.
        guard !isAuthenticating else { return }
        if ProcessInfo.processInfo.systemUptime - lastUnlockUptime < 0.8 { return }
        authError = nil
        isLocked = true
    }

    func unlock() async {
        guard enabled else {
            isLocked = false
            authError = nil
            return
        }
        guard !isAuthenticating else { return }
        isAuthenticating = true
        authError = nil
        defer { isAuthenticating = false }

        do {
            let success = try await evaluateDeviceOwner(reason: "解锁声记以查看您的私人语音日记")
            if success {
                lastUnlockUptime = ProcessInfo.processInfo.systemUptime
                isLocked = false
                authError = nil
            } else {
                authError = "身份验证未通过，请重试。"
            }
        } catch {
            authError = Self.localizedAuthError(error)
        }
    }

    func toggleEnabled(_ newValue: Bool) async {
        guard newValue != enabled else { return }
        guard !isAuthenticating else { return }
        isAuthenticating = true
        authError = nil
        defer { isAuthenticating = false }

        let reason = newValue
            ? "验证身份以开启声记隐私锁"
            : "验证身份以关闭声记隐私锁"
        do {
            let success = try await evaluateDeviceOwner(reason: reason)
            if success {
                objectWillChange.send()
                enabled = newValue
                if !newValue {
                    isLocked = false
                }
                lastUnlockUptime = ProcessInfo.processInfo.systemUptime
                authError = nil
            } else {
                authError = "身份验证未通过，未更改隐私锁设置。"
            }
        } catch {
            authError = Self.localizedAuthError(error)
        }
    }

    // MARK: - LocalAuthentication

    private func currentBiometryType() -> LABiometryType {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return context.biometryType
    }

    private func evaluateDeviceOwner(reason: String) async throws -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            throw policyError ?? LAError(.passcodeNotSet)
        }
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }

    private static func localizedAuthError(_ error: Error) -> String {
        guard let laError = error as? LAError else {
            return error.localizedDescription
        }
        switch laError.code {
        case .userCancel, .appCancel, .systemCancel:
            return "已取消验证，点击下方按钮重新解锁。"
        case .userFallback:
            return "请使用设备密码完成验证。"
        case .biometryNotAvailable:
            return "当前设备暂不支持生物识别，请使用设备密码。"
        case .biometryNotEnrolled:
            return "尚未在系统中录入生物识别信息，请使用设备密码。"
        case .biometryLockout:
            return "生物识别尝试次数过多已被锁定，请使用设备密码解锁。"
        case .passcodeNotSet:
            return "当前设备未设置锁屏密码，请先在系统设置中开启密码。"
        case .authenticationFailed:
            return "身份验证未匹配，请再试一次。"
        default:
            return laError.localizedDescription
        }
    }
}

struct PrivacyShieldView: View {
    @ObservedObject var lock: PrivacyLock
    var autoPrompt: Bool = true
    @State private var didAutoPrompt = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color.journalDeep, location: 0),
                    .init(color: Color.journal(0x132018), location: 0.55),
                    .init(color: Color.journal(0x0D1610), location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [Color.journalGold.opacity(0.16), .clear],
                center: .top,
                startRadius: 10,
                endRadius: 380
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                ZStack {
                    Circle()
                        .fill(Color.journalDeepRaised)
                        .frame(width: 92, height: 92)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.journalGold.opacity(0.32), lineWidth: 1)
                        )
                        .shadow(color: Color.journalShadow.opacity(0.35), radius: 20, y: 10)

                    Image(systemName: "lock.fill")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.journalGoldLight, Color.journalSelection],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
                .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text("声记已锁定")
                        .font(.system(size: 28, weight: .semibold, design: .serif))
                        .foregroundStyle(Color.journalOnDeep)
                        .accessibilityAddTraits(.isHeader)

                    Text("您的私人语音与文字日记受本机隐私保护")
                        .font(.subheadline)
                        .foregroundStyle(Color.journalOnDeepMuted)
                        .multilineTextAlignment(.center)
                }

                if let authError = lock.authError {
                    Label(authError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.journalDanger)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.journalDeepRaised.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .transition(.opacity)
                }

                Spacer()

                Button {
                    Task { await lock.unlock() }
                } label: {
                    HStack(spacing: 10) {
                        if lock.isAuthenticating {
                            ProgressView()
                                .tint(Color.journalOnGold)
                        } else {
                            Image(systemName: lock.biometricIcon)
                                .font(.system(size: 18, weight: .semibold))
                        }
                        Text(lock.isAuthenticating ? "正在验证…" : "使用 \(lock.biometricName) 解锁")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Color.journalOnGold)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(
                        LinearGradient(
                            colors: [Color.journalGoldLight, Color.journalSelection],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.75)
                    )
                    .shadow(color: Color.journalShadow.opacity(0.28), radius: 14, y: 8)
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.975, pressedOpacity: 0.88))
                .disabled(lock.isAuthenticating)
                .accessibilityIdentifier("privacy-unlock-button")
                .padding(.bottom, 28)
            }
            .padding(.horizontal, 28)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: lock.authError)
        .task {
            guard autoPrompt, !didAutoPrompt, lock.isLocked else { return }
            didAutoPrompt = true
            await lock.unlock()
        }
    }
}

private struct PrivacyBlurModifier: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .blur(radius: active ? 22 : 0)
            .allowsHitTesting(!active)
            .overlay {
                if active {
                    ZStack {
                        Color.journalDeep.opacity(0.76)
                            .ignoresSafeArea()
                        VStack(spacing: 12) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(Color.journalGoldLight)
                            Text("声记")
                                .font(.system(size: 24, weight: .regular, design: .serif))
                                .foregroundStyle(Color.journalOnDeep)
                        }
                    }
                    .transition(.opacity)
                    .accessibilityHidden(true)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: active)
    }
}

extension View {
    func privacyBlur(active: Bool) -> some View {
        modifier(PrivacyBlurModifier(active: active))
    }
}
