import SwiftUI
import UIKit

enum Alpha0Style {
    static let canvas = Color(red: 1, green: 0.976, blue: 0.953)
    static let card = Color(red: 1, green: 0.993, blue: 0.976)
    static let ink = Color(red: 0.149, green: 0.106, blue: 0.271)
    static let plum = Color(red: 0.298, green: 0.212, blue: 0.549)

    static func consentKey(_ userID: String) -> String { "nuri.swiftAlpha.ai.openai.\(AlphaAPI.aiConsentVersion).\(userID)" }
}

struct AlphaHome: View {
    @StateObject private var session = AlphaSession()
    @Environment(\.locale) private var locale
    @State private var recognizedChoiceOwner: String?
    @State private var authPage = AuthPage.login
    @State private var transitionError: String?

    private enum AuthPage { case login, register }

    private var chinese: Bool {
        if let language = session.user?.language, !language.isEmpty { return language.lowercased().hasPrefix("zh") }
        return AlphaLanguage.serverCode != "en" || locale.identifier.lowercased().hasPrefix("zh")
    }

    var body: some View {
        Group {
            if session.isRestoring {
                ProgressView()
            } else if let user = session.user, let token = session.token {
                signedIn(user, token)
            } else {
                signedOut
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Alpha0Style.canvas.ignoresSafeArea())
        .preferredColorScheme(.light)
        .tint(Alpha0Style.plum)
        .task { await session.restore() }
        .onChange(of: session.user?.id) { id in
            if id == nil { authPage = .login }
        }
        .alert(chinese ? "无法退出登录" : "Could not sign out", isPresented: Binding(
            get: { transitionError != nil },
            set: { if !$0 { transitionError = nil } }
        )) {
            Button(chinese ? "好" : "OK", role: .cancel) { transitionError = nil }
        } message: {
            Text(transitionError ?? "")
        }
    }

    @ViewBuilder
    private func signedIn(_ user: AlphaUser, _ token: String) -> some View {
        if recognizedChoiceOwner != user.id && UserDefaults.standard.object(forKey: Alpha0Style.consentKey(user.id)) == nil {
            AlphaStartupPermission(chinese: chinese) { allowed in
                guard session.user?.id == user.id, session.token == token else { return }
                UserDefaults.standard.set(allowed, forKey: Alpha0Style.consentKey(user.id))
                recognizedChoiceOwner = user.id
            }
            .id(user.id)
        } else if user.onboardingCompleted == true {
            AlphaWorkspace(session: session, user: user, token: token).id(user.id)
        } else {
            AlphaOnboarding(user: user, token: token, chinese: chinese, onCompleted: { refreshed in
                session.updateIdentity(refreshed, expectedToken: token)
            }, onUnauthorized: {
                try? session.expireIfCurrent(token)
            }, onBack: {
                Task {
                    do { try await session.signOut() }
                    catch is CancellationError {}
                    catch { transitionError = error.localizedDescription }
                }
            })
            .id(user.id)
        }
    }

    @ViewBuilder
    private var signedOut: some View {
        if let restorationError = session.restorationError {
            VStack(spacing: 18) {
                Text(restorationError).multilineTextAlignment(.center)
                Button(chinese ? "重试" : "Try again") { Task { await session.restore() } }
            }
            .padding(24)
        } else {
            switch authPage {
            case .login:
                AlphaLogin(session: session, chinese: chinese, onRegister: { authPage = .register })
            case .register:
                AlphaRegister(session: session, chinese: chinese, switchToLogin: { authPage = .login })
            }
        }
    }
}

private struct AlphaStartupPermission: View {
    let chinese: Bool
    let choose: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(chinese ? "选择如何使用 Nuri" : "Choose how to use Nuri")
                    .font(.system(size: 24, weight: .medium)).accessibilityAddTraits(.isHeader)
                Text(chinese ? "AI 使用许可" : "AI permission").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(chinese
                        ? "NURI 使用第三方 AI 服务商 OpenAI 生成回复、新对话的自动问候、个性化建议和推荐。"
                        : "NURI uses OpenAI, a third-party AI provider, to generate replies, initial chat greetings, and personalized suggestions.")
                    Text(chinese
                        ? "允许后，相关家庭资料（例如称呼、出生日期、居住地、育儿困扰与健康备注）和对话可能经由 NURI 发送给 OpenAI。请仅提供必要信息。"
                        : "If you allow AI, relevant family profile details such as names, birth dates, location, parenting concerns and health notes, and conversations may be sent through NURI to OpenAI. Share only what is needed.")
                    Text(chinese
                        ? "OpenAI 公开说明：API 数据默认不用于模型训练，除非客户主动选择共享。留存取决于接口与服务设置。"
                        : "OpenAI states that API data is not used for model training by default unless customers opt in. Retention depends on the API and service settings.")
                    Text(chinese
                        ? "本许可仅适用于本设备上 Nuri 应用中的当前账号和此告知版本。它独立于历史、外部研究和通知偏好。"
                        : "This permission applies to this account in Nuri on this device and to this notice version. It is separate from history, external research, and notification preferences.")
                    Text(chinese
                        ? "你可随时撤回。撤回会阻止此应用新的相关请求；已发送的请求仍可能继续完成。"
                        : "You can withdraw at any time. Withdrawal blocks new related requests from this app; requests already sent may still finish.")
                    Link(chinese ? "Nuri 隐私政策" : "Nuri privacy policy", destination: URL(string: "https://nurifam.com/privacy")!)
                        .frame(minHeight: 44)
                    Link(chinese ? "OpenAI API 数据处理声明" : "OpenAI API data-processing statement", destination: URL(string: "https://developers.openai.com/api/docs/guides/your-data")!)
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(chinese
                    ? "允许后，相关信息会发送给 OpenAI。可在个人资料中随时更改；暂不允许仍可使用非 AI 功能。"
                    : "Allowing sends relevant information to OpenAI. Change this later in your profile. Non-AI features remain available if you decline.")
                    .font(.footnote).foregroundStyle(.secondary)
                AlphaPill(chinese ? "允许使用 AI" : "Allow AI features") { choose(true) }
                AlphaPill(chinese ? "暂不允许" : "Do not allow", secondary: true) { choose(false) }
            }
            .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 12)
        }
        .foregroundStyle(Alpha0Style.ink)
        .background(Color(red: 1, green: 0.98, blue: 0.96).ignoresSafeArea())
        .accessibilityIdentifier("startup-ai-permission")
    }
}

struct AlphaPill: View {
    let label: String
    var secondary = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ label: String, secondary: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.secondary = secondary
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.body.weight(.medium))
                .foregroundStyle(secondary ? Alpha0Style.ink : .white)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(
                    secondary ? Color(red: 1, green: 0.98, blue: 0.94) : Color(red: 0.89, green: 0.48, blue: 0.50),
                    in: Capsule()
                )
                .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
    }
}

private struct AlphaLogin: View {
    @ObservedObject var session: AlphaSession
    let chinese: Bool
    let onRegister: () -> Void
    @State private var email = ""
    @State private var password = ""
    @State private var error: String?
    @State private var isSigningIn = false
    @State private var isSigningInWithGoogle = false
    @State private var showReset = false
    @State private var showVerification = false
    @FocusState private var field: Field?

    private enum Field { case email, password }

    private var authenticationInProgress: Bool { isSigningIn || isSigningInWithGoogle }

    var body: some View {
        AlphaEntryFrame(title: AlphaEntryStyle.copy("欢迎回来", "歡迎回來", "Welcome back", chinese: chinese)) {
            loginCard
        }
        .accessibilityIdentifier("alpha0-login-screen")
        .fullScreenCover(isPresented: $showVerification) {
            AlphaEmailVerification(session: session, email: normalizedEmail, chinese: chinese)
        }
        .fullScreenCover(isPresented: $showReset) {
            AlphaPasswordReset(email: normalizedEmail, chinese: chinese) { email in
                self.email = email
                password = ""
                showReset = false
            }
        }
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            AlphaEntryTabs(chinese: chinese, registering: false, disabled: authenticationInProgress, switchTab: onRegister)
            Text(AlphaEntryStyle.copy("和 Nuri 继续上次的对话。", "和 Nuri 繼續上次的對話。", "Continue your conversation with Nuri.", chinese: chinese))
                .font(AlphaEntryStyle.bodyFont())
            VStack(spacing: 16) {
                AlphaEntryField(AlphaEntryStyle.copy("邮箱", "電子郵件", "Email", chinese: chinese)) {
                    TextField("parent@example.com", text: $email)
                        .accessibilityLabel(chinese ? "邮箱" : "Email")
                        .accessibilityIdentifier("alpha0-login-email")
                        .textContentType(.username).keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($field, equals: .email).submitLabel(.next)
                        .onSubmit { field = .password }
                        .disabled(authenticationInProgress)
                }
                AlphaEntryField(AlphaEntryStyle.copy("密码", "密碼", "Password", chinese: chinese)) {
                    SecureField("••••••••", text: $password)
                        .accessibilityIdentifier("alpha0-login-password")
                        .textContentType(.password).focused($field, equals: .password).submitLabel(.go)
                        .onSubmit(signIn)
                        .disabled(authenticationInProgress)
                }
            }
            Button(AlphaEntryStyle.copy("忘记密码？", "忘記密碼？", "Forgot password?", chinese: chinese)) { showReset = true }
                .font(AlphaEntryStyle.bodyFont(size: 13)).buttonStyle(.plain)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .trailing)
                .disabled(authenticationInProgress)
            if let error {
                Text(error).font(.subheadline).foregroundStyle(Color.red)
                    .accessibilityIdentifier("alpha0-login-error")
            }
            AlphaEntryButton(AlphaEntryStyle.copy("登录", "登入", "Sign in", chinese: chinese), busy: isSigningIn, action: signIn)
                .disabled(authenticationInProgress || normalizedEmail.isEmpty || password.isEmpty)
                .accessibilityIdentifier("alpha0-login-submit")
            AlphaGoogleButton(session: session, chinese: chinese, disabled: authenticationInProgress, onBusyChange: { busy in
                isSigningInWithGoogle = busy
                if busy { field = nil; error = nil }
            }, onSignedIn: { password = "" })
        }
    }

    private var normalizedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func signIn() {
        guard !authenticationInProgress, !normalizedEmail.isEmpty, !password.isEmpty else { return }
        error = nil
        field = nil
        isSigningIn = true
        let enteredEmail = normalizedEmail
        let enteredPassword = password
        Task {
            defer { isSigningIn = false }
            do {
                try await session.signIn(email: enteredEmail, password: enteredPassword)
                password = ""
            } catch AlphaAPIError.emailVerificationRequired {
                password = ""
                showVerification = true
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct AlphaEmailVerification: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: AlphaSession
    let email: String
    let chinese: Bool
    @State private var code = ""
    @State private var verifying = false
    @State private var resending = false
    @State private var resendAt = Date().addingTimeInterval(60)
    @State private var error: String?
    @State private var notice: String?

    private var busy: Bool { verifying || resending }

    var body: some View {
        AlphaEntryFrame(title: copy("验证邮箱", "驗證電子郵件", "Verify email"), onBack: close) {
            VStack(alignment: .leading, spacing: 20) {
                Text(copy("我们已向 \(email) 发送了 6 位验证码。", "我們已向 \(email) 傳送 6 位驗證碼。", "We sent a 6-digit code to \(email)."))
                    .font(AlphaEntryStyle.bodyFont())
                AlphaEntryField(copy("验证码", "驗證碼", "Verification code")) {
                    TextField(copy("6 位验证码", "6 位驗證碼", "6-digit code"), text: $code)
                        .textContentType(.oneTimeCode).keyboardType(.numberPad)
                        .accessibilityIdentifier("verify-code")
                        .onChange(of: code) { code = alphaEntryCode($0) }
                        .onSubmit { Task { await verify() } }
                        .disabled(busy)
                }
                TimelineView(.periodic(from: .now, by: 1)) { clock in
                    let seconds = max(0, Int(ceil(resendAt.timeIntervalSince(clock.date))))
                    Button(seconds == 0 ? copy("重新发送验证码", "重新傳送驗證碼", "Resend code")
                           : copy("\(seconds) 秒后可重新发送", "\(seconds) 秒後可重新傳送", "Resend in \(seconds)s")) {
                        Task { await resend() }
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .disabled(seconds > 0 || busy)
                    .accessibilityIdentifier("verify-resend")
                }
                if let error { Text(error).font(.footnote).foregroundStyle(Color.red) }
                if let notice { Text(notice).font(.footnote).foregroundStyle(AlphaEntryStyle.secondary) }
                AlphaEntryButton(copy("验证并继续", "驗證並繼續", "Verify and continue"), busy: verifying) { Task { await verify() } }
                    .disabled(busy || code.count != 6)
                    .accessibilityIdentifier("verify-submit-btn")
                Button(copy("换一个邮箱", "換一個電子郵件", "Use a different email"), action: close)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .disabled(busy)
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func close() {
        if !busy { dismiss() }
    }

    private func verify() async {
        guard !busy, code.count == 6 else { return }
        verifying = true
        error = nil
        notice = nil
        defer { verifying = false }
        do {
            try await session.verify(email: email, code: code)
            dismiss()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func resend() async {
        guard !busy, resendAt <= .now else { return }
        resending = true
        error = nil
        notice = nil
        defer { resending = false }
        do {
            let response: AlphaEmailCooldown = try await AlphaAPI().send(
                "/auth/resend-verification", body: ["email": email, "language": AlphaLanguage.serverCode]
            )
            resendAt = Date().addingTimeInterval(Double(max(0, response.resendAfter)))
            code = ""
            notice = copy("验证码已重新发送。", "驗證碼已重新傳送。", "A new verification code was sent.")
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func copy(_ simplified: String, _ traditional: String, _ english: String) -> String {
        AlphaEntryStyle.copy(simplified, traditional, english, chinese: chinese)
    }
}

struct AlphaPasswordReset: View {
    @Environment(\.dismiss) private var dismiss
    @State var email: String
    let chinese: Bool
    var returnToLogin = true
    let onReset: (String) -> Void
    @State private var code = ""
    @State private var newPassword = ""
    @State private var confirmation = ""
    @State private var step = Step.email
    @State private var resendAt = Date.distantPast
    @State private var busy = false
    @State private var error: String?

    private enum Step { case email, code, done }

    var body: some View {
        AlphaEntryFrame(title: step == .done ? copy("密码已更新", "密碼已更新", "Password updated")
                        : copy("重置密码", "重設密碼", "Reset password"), onBack: close) {
            VStack(alignment: .leading, spacing: 20) {
                switch step {
                case .email:
                    Text(copy("输入注册时用的邮箱，我们会发一个 6 位验证码。", "輸入註冊時使用的電子郵件，我們會傳送 6 位驗證碼。", "Enter your account email to receive a 6-digit code."))
                        .font(AlphaEntryStyle.bodyFont())
                    AlphaEntryField(copy("邮箱", "電子郵件", "Email")) {
                        TextField("parent@example.com", text: $email)
                            .textContentType(.emailAddress).keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .disabled(busy)
                            .accessibilityIdentifier("forgot-email")
                    }
                    errors
                    AlphaEntryButton(copy("发送验证码", "傳送驗證碼", "Send verification code"), busy: busy) { Task { await sendCode() } }
                        .disabled(busy || normalizedEmail.isEmpty)
                        .accessibilityIdentifier("forgot-send-btn")
                case .code:
                    Text(copy("输入邮件里的验证码，并设置新密码。", "輸入郵件中的驗證碼，再設定新密碼。", "Enter the code from your email and choose a new password."))
                        .font(AlphaEntryStyle.bodyFont())
                    AlphaEntryField(copy("验证码", "驗證碼", "Verification code")) {
                        TextField(copy("输入邮箱中的验证码", "輸入電子郵件中的驗證碼", "Code from your email"), text: $code)
                            .textContentType(.oneTimeCode).keyboardType(.numberPad)
                            .onChange(of: code) { code = alphaEntryCode($0) }
                            .disabled(busy)
                            .accessibilityIdentifier("forgot-code")
                    }
                    AlphaEntryField(copy("新密码（至少6位）", "新密碼（至少 6 個字元）", "New password (at least 6 characters)")) {
                        SecureField("••••••••", text: $newPassword)
                            .textContentType(.newPassword).disabled(busy)
                            .accessibilityIdentifier("forgot-new-password")
                    }
                    AlphaEntryField(copy("再次输入", "再次輸入", "Confirm new password")) {
                        SecureField("••••••••", text: $confirmation)
                            .textContentType(.newPassword).disabled(busy)
                            .accessibilityIdentifier("forgot-confirm-password")
                    }
                    if !confirmation.isEmpty && confirmation != newPassword {
                        Text(copy("两次输入的密码不一致。", "兩次輸入的密碼不一致。", "Passwords do not match."))
                            .font(.footnote).foregroundStyle(Color.red)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { clock in
                        let seconds = max(0, Int(ceil(resendAt.timeIntervalSince(clock.date))))
                        Button(seconds == 0 ? copy("重新发送验证码", "重新傳送驗證碼", "Resend code")
                               : copy("\(seconds) 秒后可重新发送", "\(seconds) 秒後可重新傳送", "Resend in \(seconds)s")) {
                            Task { await sendCode() }
                        }
                        .buttonStyle(.plain)
                        .font(.footnote)
                        .frame(minHeight: 44)
                        .disabled(seconds > 0 || busy)
                        .accessibilityIdentifier("forgot-resend")
                    }
                    errors
                    AlphaEntryButton(copy("保存新密码", "儲存新密碼", "Save new password"), busy: busy) { Task { await reset() } }
                        .disabled(busy || !canReset)
                        .accessibilityIdentifier("forgot-reset-btn")
                case .done:
                    Text(copy("现在可以使用新密码登录。", "現在可以用新密碼登入。", "You can now log in with your new password."))
                        .font(AlphaEntryStyle.bodyFont())
                    AlphaEntryButton(returnToLogin ? copy("返回登录", "返回登入", "Back to login") : copy("完成", "完成", "Done"), action: close)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    @ViewBuilder
    private var errors: some View {
        if let error { Text(error).font(.footnote).foregroundStyle(Color.red) }
    }

    private var normalizedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var canReset: Bool { code.count == 6 && newPassword.count >= 6 && newPassword.utf8.count <= 72 && newPassword == confirmation }

    private func close() {
        guard !busy else { return }
        if step == .done { onReset(normalizedEmail) }
        dismiss()
    }

    private func sendCode() async {
        guard !busy, !normalizedEmail.isEmpty, resendAt <= .now else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let response: AlphaEmailCooldown = try await AlphaAPI().send(
                "/auth/password/forgot", body: ["email": normalizedEmail, "language": AlphaLanguage.serverCode]
            )
            resendAt = Date().addingTimeInterval(Double(max(0, response.resendAfter)))
            code = ""
            step = .code
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func reset() async {
        guard !busy, canReset else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let _: ResetReply = try await AlphaAPI().send(
                "/auth/password/reset", body: ["email": normalizedEmail, "code": code, "new_password": newPassword]
            )
            code = ""
            newPassword = ""
            confirmation = ""
            step = .done
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func copy(_ simplified: String, _ traditional: String, _ english: String) -> String {
        AlphaEntryStyle.copy(simplified, traditional, english, chinese: chinese)
    }

    private struct ResetReply: Decodable {}
}

private struct AlphaEmailCooldown: Decodable {
    let resendAfter: Int
    enum CodingKeys: String, CodingKey { case resendAfter = "resend_after" }
}

private func alphaEntryCode(_ text: String) -> String {
    String(text.filter { $0.isASCII && $0.isNumber }.prefix(6))
}

private struct AlphaRoomBackdrop: View {
    var showMascot = false
    var dim = false

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / 402
            ZStack(alignment: .topLeading) {
                Image("AlphaRoom")
                    .resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                if showMascot {
                    Image("AlphaRoomShadow").resizable().scaledToFit()
                        .frame(width: 395 * scale, height: 332 * scale)
                        .offset(x: 7 * scale, y: 333 * scale)
                        .blendMode(.multiply)
                    Image("AlphaRoomMascot").resizable().scaledToFit()
                        .frame(width: 221.2653 * scale, height: 295.90546 * scale)
                        .offset(x: 116.36735 * scale, y: 324.04724 * scale)
                }
                if dim { Color(red: 0.3, green: 0.24, blue: 0.29).opacity(0.22) }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

@MainActor
private struct AlphaWorkspace: View {
    @ObservedObject var session: AlphaSession
    let user: AlphaUser
    let token: String

    @AppStorage(AlphaSettingsLanguage.revisionKey) private var languageRevision = 0
    @State private var tab: Tab = .landing
    @StateObject private var mainChat = AlphaMainChatCache()
    @Environment(\.scenePhase) private var workspacePhase
    @State private var chatReturnTab: Tab = .landing
    @State private var selectedCheckinID: String?
    @State private var notificationSessionID: String?
    @State private var aiAllowed = false
    @State private var showSettings = false
    @State private var signOutError: String?
    @State private var homePush: AlphaHomePushDestination?
    @State private var withdrawnVideoKeys: Set<String> = []
    @State private var post: AlphaHomeRecommendation?
    @State private var video: AlphaHomeRecommendation?
    @State private var homeDays = AlphaHomeDays()
    @State private var resumeHome = false
    @State private var postStatus: DailyStatus = .loading
    @State private var preview: ConversationPreview?
    @State private var previewFailed = false
    @State private var checkin: MainCheckin?
    @State private var refreshID = 0

    private enum Tab: CaseIterable {
        case home, chat, updates
#if !NURI_PUBLIC
        case community
#endif
        static var landing: Tab {
#if NURI_PUBLIC
            return .updates
#else
            return .home
#endif
        }
        static var visible: [Tab] {
#if NURI_PUBLIC
            return [.updates, .chat]
#else
            return allCases
#endif
        }
        var icon: String {
            switch self {
            case .home: return "PushP01Home"
            case .chat: return "PushP01Chat"
            case .updates: return "PushP01Bell"
#if !NURI_PUBLIC
            case .community: return "PushP01Community"
#endif
            }
        }

        var accessibilityID: String {
            switch self {
            case .home: return "nuri-tab-home"
            case .chat: return "nuri-tab-chat"
            case .updates: return "nuri-tab-push"
#if !NURI_PUBLIC
            case .community: return "nuri-tab-community"
#endif
            }
        }
    }

    private enum DailyStatus: String, Decodable {
        case ready, pending, empty, unavailable, disabled, loading
    }

    private var languageCode: String {
        _ = languageRevision
        return AlphaSettingsLanguage.effective(userID: user.id, accountLanguage: user.language)
    }

    private var chinese: Bool { languageCode.hasPrefix("zh") }
    private var consentKey: String { Alpha0Style.consentKey(user.id) }
    private var name: String { user.nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private var greetingName: String {
        name.count > 8 && containsHan(name) ? String(name.prefix(8)) + "…" : name
    }

    private let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    private let muted = Color(red: 112 / 255, green: 106 / 255, blue: 116 / 255)
    private let selectedTabColor = Color(red: 236 / 255, green: 121 / 255, blue: 133 / 255)
    private let profilePurple = Color(red: 115 / 255, green: 92 / 255, blue: 132 / 255)

    var body: some View {
        GeometryReader { geometry in
            NavigationView {
                workspacePage
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if tab != .chat {
                            navigation
                                // Keep the carousel and Community pager clear of the shared dock.
                                .padding(.top, tab == .updates ? 0 : 18)
                                .padding(.bottom, max(20, geometry.safeAreaInsets.bottom - 14))
                        }
                    }
                    .ignoresSafeArea(.container, edges: tab == .chat ? [] : .bottom)
            }
            .navigationViewStyle(.stack)
        }
        .onAppear { aiAllowed = UserDefaults.standard.bool(forKey: consentKey) }
        .onChange(of: workspacePhase) { phase in
            // The initial .active transition already has a home task.
            if phase == .background {
                resumeHome = true
                mainChat.reset()
            } else if phase == .active && resumeHome {
                resumeHome = false
                refreshHome()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            refreshHome()
        }
        .onChange(of: tab) { destination in
            if destination != .updates { homePush = nil }
        }
        .onChange(of: withdrawnVideoKeys) { keys in
            if let card = video, keys.contains(card.videoKey) { video = nil }
        }
        .onChange(of: languageCode) { _ in
            withdrawnVideoKeys.removeAll()
            post = nil
            video = nil
            postStatus = .loading
            homePush = nil
            refreshID += 1
        }
        .onChange(of: token) { _ in
            notificationSessionID = nil
            withdrawnVideoKeys.removeAll()
            post = nil
            video = nil
            postStatus = .loading
            homePush = nil
            refreshID += 1
            mainChat.clearDraft()
            mainChat.reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            mainChat.reset()
        }
        .fullScreenCover(isPresented: $showSettings) {
            AlphaSettings(
                user: user, token: token, aiAllowed: aiAllowed, onConsentChanged: setPermission,
                onUserUpdated: { session.updateIdentity($0, expectedToken: token) },
                onUnauthorized: expireSession, onSignOut: {
                    try await session.signOut()
                    mainChat.clearDraft()
                }, exitSettings: { showSettings = false }
            ).id(user.id)
        }
        .alphaPushRouting(userID: user.id, token: token, aiAllowed: aiAllowed, chinese: chinese,
                          languageCode: languageCode, showingSettings: showSettings,
                          onOpenChat: openNotificationChat, onUnauthorized: expireSession)
        .alert(copy("登录状态未能更新", "登录狀態未能更新", "Could not update sign-in"),
               isPresented: Binding(get: { signOutError != nil }, set: { if !$0 { signOutError = nil } })) {
            Button(copy("好", "好", "OK")) { signOutError = nil }
        } message: { Text(signOutError ?? "") }
    }

    @ViewBuilder
    private var workspacePage: some View {
        switch tab {
        case .home:
            home.navigationBarHidden(true)
        case .chat:
            AlphaChat(userID: user.id, token: token, notificationSessionID: notificationSessionID,
                      checkinID: selectedCheckinID, cache: mainChat, onUnauthorized: expireSession,
                      aiAllowed: aiAllowed, onBack: returnFromChat, onRequestAI: { showSettings = true })
                .id(notificationSessionID)
                .environment(\.locale, Locale(identifier: languageCode))
                .navigationBarHidden(true)
        case .updates:
            AlphaForYou(userID: user.id, token: token, localeCode: languageCode,
                        aiAllowed: aiAllowed, onUnauthorized: expireSession, homePush: $homePush,
                        withdrawnVideoKeys: $withdrawnVideoKeys)
#if NURI_PUBLIC
                .overlay(alignment: .topTrailing) { profileButton.padding(.trailing, 18) }
#endif
#if !NURI_PUBLIC
        case .community:
            AlphaCommunity(token: token, chinese: chinese, language: languageCode,
                           accountID: user.id, accountName: name, profilePhotoURL: user.profilePhotoURL,
                           onAccount: { showSettings = true },
                           canShareQuestion: {
                               session.user?.id == user.id && session.token == token
                                   && UserDefaults.standard.bool(forKey: consentKey)
                           },
                           onUnauthorized: expireSession)
#endif
        }
    }

    private var home: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                homeHeader
                homeChatCard
                    .padding(.horizontal, 24)
                    .padding(.top, 15)
                Spacer(minLength: 4)
                recommendations(width: geometry.size.width)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { AlphaRoomBackdrop(showMascot: true) }
        .accessibilityIdentifier("home-screen")
        .task(id: HomeRequestKey(allowed: aiAllowed, language: languageCode, revision: refreshID)) {
            async let conversation: Void = loadConversationPreview()
            if aiAllowed {
                let days = AlphaHomeDays()
                if homeDays.today != days.today { withdrawnVideoKeys.removeAll() }
                homeDays = days
                let feed = AlphaHomeFeed(userID: user.id, token: token, locale: languageCode, days: days)
                async let dailyPost: Void = loadDaily(feed, isVideo: false)
                async let dailyVideo: Void = loadDaily(feed, isVideo: true)
                async let newCheckin: Void = loadMainCheckin()
                _ = await (dailyPost, dailyVideo, newCheckin)
            } else {
                post = nil
                video = nil
                checkin = nil
                postStatus = .disabled
            }
            await conversation
        }
    }

    private var profileButton: some View {
            Button { showSettings = true } label: {
                AlphaProfilePortrait(user: user, name: name, size: 32)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copy("打开设置", "開啟設定", "Open settings"))
            .accessibilityIdentifier("home-settings")
    }

    private var homeHeader: some View {
        HStack(spacing: 10) {
            Image("AlphaChatAvatar")
                .resizable().scaledToFill()
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .accessibilityHidden(true)
            title(
                greetingName.isEmpty
                    ? copy("欢迎回来", "歡迎回來", "Welcome back")
                    : copy("欢迎，\(greetingName)！", "歡迎，\(greetingName)！", "Welcome, \(greetingName)!"),
                size: 20, secondary: true
            )
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            profileButton
        }
        .padding(.leading, 16)
        .padding(.trailing, 18)
        .frame(height: 60)
    }

    private func recommendations(width: CGFloat) -> some View {
        let cardWidth = min(330, max(1, width - 52))
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if let post {
                    Button { openPush(.recommendation(post)) } label: {
                        postCard(post).frame(width: cardWidth)
                    }
                    .accessibilityIdentifier("home-daily-post-card")
                } else if video == nil {
                    Button {
                        if !aiAllowed || postStatus == .disabled { showSettings = true }
                        else if postStatus == .empty { tab = .updates }
                        else { refreshID += 1 }
                    } label: { postCard(nil).frame(width: cardWidth) }
                    .accessibilityIdentifier("home-daily-post-empty")
                }
                if let video {
                    Button { openPush(.recommendation(video)) } label: {
                        videoCard(video).frame(width: cardWidth)
                    }
                    .accessibilityIdentifier("home-daily-video-card")
                }
#if !NURI_PUBLIC
                Button { openPush(.nearby) } label: {
                    VStack(alignment: .leading) {
                        title(copy("附近亲子活动", "附近親子活動", "Nearby family activities"), size: 18)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        title(copy("活动时间、地点和适龄推荐", "活動時間、地點和適齡推薦", "Dates, venues and age guidance"),
                              size: 12, secondary: true)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
                    .frame(height: 112)
                    .frame(width: cardWidth, alignment: .leading)
                    .background { cardBackground() }
                }
                .accessibilityIdentifier("home-local-activities-card")
#endif
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 24)
            .padding(.top, 15)
            .padding(.bottom, 22)
        }
        .frame(height: 156)
        .accessibilityIdentifier("home-recommendations")
    }

    private func postCard(_ post: AlphaHomeRecommendation?) -> some View {
        VStack(alignment: .leading) {
            title(post.map(postTitle) ?? dailyStatusCopy, size: 18)
                .lineLimit(1)
            Spacer(minLength: 4)
            title(post.flatMap(summarySource) ?? copy("推荐给您", "推薦給您", "Recommended for you"),
                  size: 12, secondary: true)
                .lineLimit(1)
                .accessibilityIdentifier("home-daily-post-source-line")
        }
        .padding(.horizontal, 20)
        .padding(.top, 33)
        .padding(.bottom, 20)
        .frame(height: 112)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { cardBackground() }
    }

    private func videoCard(_ video: AlphaHomeRecommendation) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .bottomLeading) {
                Color(red: 116 / 255, green: 107 / 255, blue: 126 / 255)
                AsyncImage(url: video.videoThumbnail) { phase in
                    if let image = phase.image {
                        GeometryReader { geometry in
                            image.resizable().scaledToFill()
                                .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                    }
                }
                Image("AlphaHomeVideoPlay")
                    .resizable().scaledToFit()
                    .frame(width: 20, height: 20)
                    .frame(width: 30, height: 30)
                    .background(Color(red: 227 / 255, green: 214 / 255, blue: 237 / 255).opacity(0.96), in: Circle())
                    .padding(4)
            }
            .frame(width: 72, height: 80)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                title(copy("YouTube 视频", "YouTube 影片", "YouTube video"), size: 12)
                title(videoTitle(video), size: 18)
                    .lineLimit(1)
                    .accessibilityIdentifier("home-daily-video-external-title")
                title(video.day == homeDays.yesterday ? yesterdayLabel : copy("育儿精选", "育兒精選", "Parenting picks"), size: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 12)
        .padding(.trailing, 20)
        .padding(.vertical, 16)
        .frame(height: 112)
        .background {
            cardBackground(fill: Color(red: 235 / 255, green: 223 / 255, blue: 216 / 255).opacity(0.75))
        }
    }

    // The push tab owns the reader. Capture the tapped card before a late
    // home refresh can change the carousel or a second tap can replace it.
    private func openPush(_ destination: AlphaHomePushDestination) {
        guard isCurrentHome, homePush == nil else { return }
        if case .recommendation = destination, !aiAllowed { return }
        homePush = destination
        tab = .updates
    }

    private var homeChatCard: some View {
        Button { openHomeChat() } label: {
            VStack(alignment: .leading, spacing: 7) {
                title(
                    greetingName.isEmpty ? copy("早上好", "早上好", "Good morning")
                        : copy("早上好，\(greetingName)", "早上好，\(greetingName)", "Good morning, \(greetingName)"),
                    size: 14, secondary: true
                )
                .lineLimit(1)
                .frame(height: 44)
                title(chatMemo, size: 18)
                    .lineLimit(2)
                    .accessibilityIdentifier("home-nuri-memo")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 46)
            .frame(maxWidth: .infinity, minHeight: 169, alignment: .topLeading)
            .background { cardBackground() }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copy("展开完整对话", "展開完整對話", "Open full conversation"))
        .accessibilityIdentifier("home-nuri-action")
    }

    private var chatMemo: String {
        if previewFailed {
            return copy("上次的对话暂时没能加载，点一下再试试。", "上次的對話暫時沒能載入，點一下再試試。", "Your last conversation couldn’t load. Tap to try again.")
        }
        if let line = checkinLine { return line }
        if checkin?.state == "ready", checkin?.line?.isEmpty == false {
            return copy("欢迎回来。想从哪里聊起？", "歡迎回來。想從哪裡聊起？", "Welcome back. Where would you like to start?")
        }
        if checkin?.state == "active" {
            return copy("刚才的话还没聊完，要接着聊吗？", "剛才的話還沒聊完，要接著聊嗎？", "Want to pick up where we left off?")
        }
        if preview?.lastUserMessage != nil {
            return copy("欢迎回来。宝宝这几天怎么样？想聊的时候我都在。", "歡迎回來。寶寶這幾天怎麼樣？想聊的時候我都在。", "Welcome back. How has your little one been? I’m here whenever you want to talk.")
        }
        if let memory = preview?.memoryPreview?.text.trimmingCharacters(in: .whitespacesAndNewlines),
           !memory.isEmpty, memory != "[图片]" {
            let excerpt = memory.count > 18 ? String(memory.prefix(18)) + "…" : memory
            return copy("我记得你提过“\(excerpt)”。最近有新变化吗？", "我記得你提過「\(excerpt)」。最近有新變化嗎？", "I remember you mentioned “\(excerpt)”. Has anything changed recently?")
        }
        if preview == nil {
            return copy("正在整理我们上次的对话…", "正在整理我們上次的對話…", "Getting our last conversation ready…")
        }
        return copy("今天想聊聊什么？我在这里陪你。", "今天想聊聊什麼？我在這裡陪你。", "What would you like to talk about today? I’m here with you.")
    }

    private var checkinLine: String? {
        guard checkin?.state == "ready",
              let line = checkin?.line?.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.isEmpty, containsHan(line) == chinese else { return nil }
        return line
    }

    private var dailyStatusCopy: String {
        switch postStatus {
        case .loading, .pending:
            return copy("正在为你整理推荐…", "正在為你整理推薦…", "Finding something for you…")
        case .disabled:
            return copy("这项推荐暂未开放", "這項推薦暫未開放", "This recommendation is not available")
        case .unavailable:
            return copy("加载失败，点此重试", "載入失敗，點此重試", "Could not load — tap to retry")
        case .ready, .empty:
            return copy("浏览推送内容", "瀏覽推送內容", "Explore recommendations")
        }
    }

    private var yesterdayLabel: String { copy("昨日推荐", "昨日推薦", "Yesterday’s pick") }

    private func postTitle(_ post: AlphaHomeRecommendation) -> String {
        if post.isLearningCard { return post.title }
        guard post.locale.map({ $0 == languageCode }) ?? (containsHan(post.title) == chinese) else {
            return copy("为你找到的育儿话题", "為你找到的育兒話題", "A parenting topic for you")
        }
        return post.title
    }

    private func summarySource(_ post: AlphaHomeRecommendation) -> String? {
        if post.day == homeDays.yesterday { return yesterdayLabel }
        guard let count = post.sourceCount else { return nil }
        guard count > 0 else {
            return copy("参考来源暂时无法查看", "參考來源暫時無法查看", "Sources aren’t available right now")
        }
        return copy("参考全网\(count)篇内容", "參考全網\(count)篇內容",
                    "Based on \(count) \(count == 1 ? "source" : "sources")")
    }

    private func videoTitle(_ video: AlphaHomeRecommendation) -> String {
        let topic = video.concern?
            .replacingOccurrences(of: #"<[^>]*>|https?://\S+|\S+@\S+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !topic.isEmpty && (chinese || !containsHan(topic)) {
            let excerpt = String(topic.prefix(48))
            return copy("聊聊「\(excerpt)」", "聊聊「\(excerpt)」", "Let’s talk about \(excerpt)")
        }
        return copy("想聊的时候，Nuri 都在", "想聊的時候，Nuri 都在", "Nuri is here when you want to talk")
    }

    // P01 dock. The SVGs include the Push selection colors, so tint every
    // icon from the active tab rather than retaining the bell's original pink.
    private var navigation: some View {
        HStack(spacing: 0) {
            ForEach(Tab.visible, id: \.self) { item in
                if item != Tab.visible.first { Spacer(minLength: 0) }
                let selected = tab == item
                Button {
                    if item == .chat { openChat() } else { tab = item }
                } label: {
                    Image(item.icon).renderingMode(.template).resizable()
                        .frame(width: 26, height: 26)
                        .foregroundStyle(selected ? selectedTabColor : ink)
                        .frame(maxWidth: 72).frame(height: 46).contentShape(Rectangle())
                        .background(selected ? Color.white.opacity(0.66) : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tabLabel(item))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(item.accessibilityID)
            }
        }
        .padding(.horizontal, 12).frame(maxWidth: 346).frame(height: 56)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color(red: 1, green: 254/255, blue: 252/255).opacity(0.78), in: Capsule())
        .shadow(color: ForYouColor.plum.opacity(0.10), radius: 7, y: 5)
        .padding(.horizontal, 28)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nuri-tab-bar")
    }

    private func tabLabel(_ tab: Tab) -> String {
        switch tab {
        case .home: return copy("首页", "首頁", "Home")
        case .chat: return copy("对话", "對話", "Chat")
        case .updates: return copy("推送", "推送", "For You")
#if !NURI_PUBLIC
        case .community: return copy("社区", "社區", "Community")
#endif
        }
    }

    private func title(_ value: String, size: CGFloat, secondary: Bool = false) -> some View {
        Text(value)
            .font(AlphaWelcomeFont.font(size: size, medium: true, simplified: languageCode == "zh-CN"))
            .foregroundStyle(secondary ? muted : ink)
    }

    private func cardBackground(fill: Color = .white.opacity(0.5)) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28).fill(.regularMaterial)
            RoundedRectangle(cornerRadius: 28).fill(fill)
        }
        .shadow(color: Color(red: 92 / 255, green: 86 / 255, blue: 98 / 255).opacity(0.18), radius: 8, y: 1)
    }

    private func containsHan(_ value: String) -> Bool {
        value.range(of: #"\p{Han}"#, options: .regularExpression) != nil
    }

    private func copy(_ simplified: String, _ traditional: String, _ english: String) -> String {
        chinese ? (languageCode == "zh-TW" ? traditional : simplified) : english
    }

    private func openHomeChat() {
        guard tab == .home else { return }
        if let checkin, let id = checkin.id, checkinLine != nil, checkin.opened != true, aiAllowed {
            openChat(checkinID: id)
        } else {
            openChat()
        }
    }

    private func openChat(checkinID: String? = nil) {
        guard tab != .chat else { return }
        chatReturnTab = tab
        selectedCheckinID = checkinID
        tab = .chat
    }

    private func openNotificationChat(_ sessionID: String) {
        if tab != .chat { chatReturnTab = tab }
        selectedCheckinID = nil
        notificationSessionID = sessionID
        tab = .chat
    }

    private func returnFromChat() {
        tab = chatReturnTab
        notificationSessionID = nil
        selectedCheckinID = nil
    }

    private func refreshHome() {
        guard isCurrentHome else { return }
        refreshID += 1
    }

    private func loadDaily(_ feed: AlphaHomeFeed, isVideo: Bool) async {
        let lang = languageCode
        let revision = refreshID
        // Do not let a late response move an open reader to a different article.
        func current() -> Bool {
            !Task.isCancelled && isCurrentHome && aiAllowed &&
                lang == languageCode && revision == refreshID && feed.days == homeDays
        }
        guard current() else { return }
        let existing = isVideo ? video : post
        if let day = existing?.day, day != feed.days.today && day != feed.days.yesterday {
            if isVideo { video = nil } else { post = nil }
        }
        // Preserve only the current account's visible, same-day edition during
        // transport failures or generation. A withdrawal always takes priority.
        let prior = isVideo ? video : post
        if !isVideo && post == nil { postStatus = .loading }
        var fallback: AlphaHomeRecommendation?
        // A generation claim can stay pending for 120 seconds. Allow one
        // refresh beyond that window without repeating notification lookups.
        let lastPoll = 25
        for attempt in 0...lastPoll {
            guard current() else { return }
            do {
                let response: AlphaHomeFeed.Result
                do {
                    response = try await feed.today(video: isVideo)
                } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
                catch is CancellationError { return }
                catch let failure as AlphaAPIError where failure.isTransient {
                    guard current(), !feed.canKeep(prior) else { return }
                    response = .init(state: "unavailable", card: nil, retry: 5)
                }
                guard current() else { return }
                let state = DailyStatus(rawValue: response.state) ?? .unavailable
                // A failed or withdrawn video is not a request for a different one.
                if isVideo && (state == .unavailable || (state == .ready && response.card == nil)) {
                    video = nil
                    return
                }
                if state == .pending, response.card == nil, feed.canKeep(prior) {
                    guard attempt < lastPoll else { return }
                    try await Task.sleep(nanoseconds: UInt64(response.retry) * 1_000_000_000)
                    continue
                }
                // Resolve yesterday only once, not for every generation poll.
                if attempt == 0, response.card == nil, state != .disabled {
                    do {
                        fallback = try await feed.fallback(video: isVideo)
                    } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
                    catch is CancellationError { return }
                    catch {
                        // The two sources fail independently. Keep polling today.
                        if state != .pending { throw error }
                    }
                }
                guard current() else { return }
                let selected = state == .disabled ? nil : (response.card ?? fallback)
                if isVideo, let selected, withdrawnVideoKeys.contains(selected.videoKey) {
                    video = nil
                    return
                }
                if let selected { feed.remember(selected) }
                if isVideo {
                    video = selected
                } else {
                    post = selected
                    if selected != nil { postStatus = .ready }
                    else if state == .ready { postStatus = .empty }
                    else if state == .pending && attempt == lastPoll { postStatus = .unavailable }
                    else { postStatus = state }
                }
                guard state == .pending && attempt < lastPoll else { return }
                try await Task.sleep(nanoseconds: UInt64(response.retry) * 1_000_000_000)
            } catch AlphaAPIError.unauthorized {
                if current() { expireSession() }
                return
            } catch {
                guard current() else { return }
                if isVideo { video = nil }
                else { post = nil; postStatus = .unavailable }
                return
            }
        }
    }

    private func loadConversationPreview() async {
        previewFailed = false
        do {
            let value: ConversationPreview = try await AlphaAPI().get("/chat/main/preview", token: token)
            guard !Task.isCancelled, isCurrentHome else { return }
            preview = value
            if aiAllowed && workspacePhase != .background {
                mainChat.prime(sessionID: value.sessionID, lastMessageID: value.lastMessage?.id,
                               unique: value.sessionIsUnique == true, token: token, onUnauthorized: expireSession)
            }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { expireSession() }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, isCurrentHome { previewFailed = true }
        }
    }

    private func loadMainCheckin() async {
        guard !Task.isCancelled, isCurrentHome, aiAllowed else { return }
        do {
            let value: MainCheckin = try await AlphaAPI().get("/chat/main/checkin", token: token)
            if !Task.isCancelled, isCurrentHome, aiAllowed { checkin = value }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { expireSession() }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, isCurrentHome { checkin = nil }
        }
    }

    private var isCurrentHome: Bool { tab == .home && session.user?.id == user.id && session.token == token }

    private func setPermission(_ allowed: Bool) {
        mainChat.reset()
        UserDefaults.standard.set(allowed, forKey: consentKey)
        #if !NURI_PUBLIC
        if !allowed { AlphaVoiceAccess.shared.setApproval(false, token: token) }
        #endif
        aiAllowed = allowed
    }

    private func expireSession() {
        guard session.token == token else { return }
        mainChat.clearDraft()
        mainChat.reset()
        do { try session.expireIfCurrent(token) } catch { signOutError = error.localizedDescription }
    }

    private struct HomeRequestKey: Equatable {
        let allowed: Bool
        let language: String
        let revision: Int
    }

    private struct ConversationPreview: Decodable {
        struct Message: Decodable { let text: String }
        struct Latest: Decodable { let id: String? }
        let sessionID: String?
        let sessionIsUnique: Bool?
        let lastMessage: Latest?
        let lastUserMessage: Message?
        let memoryPreview: Message?

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case sessionIsUnique = "session_is_unique"
            case lastMessage = "last_message"
            case lastUserMessage = "last_user_message"
            case memoryPreview = "memory_preview"
        }
    }

    private struct MainCheckin: Decodable {
        let state: String
        let id: String?
        let line: String?
        let opened: Bool?
    }

}

private struct AlphaAIPermission: View {
    let chinese: Bool
    let onAllow: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(chinese ? "允许 Nuri 使用 AI？" : "Allow Nuri to use AI?")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(chinese
                     ? "聊天和个性化推荐可能会将你主动提供的内容和相关资料发送给 OpenAI 处理。你可以在个人资料里随时撤回许可。"
                     : "Chat and personalized recommendations may send the content you share and relevant profile information to OpenAI for processing. You can withdraw permission in your profile.")
                    .fixedSize(horizontal: false, vertical: true)
                if let url = URL(string: "https://nurifam.com/privacy") {
                    Link(chinese ? "Nuri 隐私政策" : "Nuri privacy policy", destination: url)
                }
                Button(chinese ? "同意并继续" : "Allow and continue", action: onAllow)
                    .buttonStyle(.borderedProminent).controlSize(.large)
            }
            .foregroundStyle(Alpha0Style.ink).padding(26)
            .frame(maxWidth: 520, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(Alpha0Style.canvas.ignoresSafeArea())
    }
}

private struct AlphaToday: View {
    let token: String
    let chinese: Bool
    let onUnauthorized: () -> Void
    @State private var result: Reply?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let card = result?.card {
                    Text(card.headline).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let situation = card.situation, !situation.isEmpty { Text(situation).foregroundStyle(.secondary) }
                    ForEach(Array(card.takeaways.enumerated()), id: \.offset) { _, takeaway in
                        Text(takeaway).fixedSize(horizontal: false, vertical: true)
                    }
                    if let excerpt = card.excerpt, !excerpt.isEmpty { Text(excerpt).italic() }
                    if let explanation = card.explanation, !explanation.isEmpty { Text(explanation) }
                    if let caution = card.caution, !caution.isEmpty { Text(caution).foregroundStyle(.secondary) }
                    ForEach(card.validSources, id: \.self) { source in
                        if let url = source.safeURL { Link(source.label ?? (chinese ? "查看来源" : "View source"), destination: url) }
                    }
                } else if !loading {
                    Text(error ?? emptyMessage).foregroundStyle(.secondary)
                    Button(chinese ? "刷新" : "Refresh") { Task { await load() } }
                }
                if loading { ProgressView() }
            }
            .frame(maxWidth: 520, alignment: .leading).padding(24)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(Alpha0Style.canvas.ignoresSafeArea())
        .navigationTitle(chinese ? "今日推荐" : "Today's recommendation")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private var emptyMessage: String {
        switch result?.state {
        case "pending":
            return chinese ? "Nuri 正在准备今天的推荐。" : "Nuri is preparing today's recommendation."
        case "unavailable":
            return chinese ? "暂时无法加载今日推荐，请稍后重试。" : "Today's recommendation is temporarily unavailable."
        default:
            return chinese ? "今天暂时没有推荐。" : "There is no recommendation for today yet."
        }
    }

    private func load() async {
        guard !loading else { return }
        error = nil
        loading = true
        defer { loading = false }
        do {
            result = try await AlphaAPI().get(Self.endpoint(chinese: chinese), token: token)
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func endpoint(chinese: Bool) -> String {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "tz", value: TimeZone.current.identifier),
            URLQueryItem(name: "locale", value: chinese ? (AlphaLanguage.serverCode == "zh-TW" ? "zh-TW" : "zh-CN") : "en"),
        ]
        return "/feed/daily-post" + (query.string ?? "")
    }

    struct Reply: Decodable { let state: String; let card: Card? }
    struct Card: Decodable {
        let headline: String
        let takeaways: [String]
        let excerpt: String?
        let situation: String?
        let explanation: String?
        let caution: String?
        let sources: [Source]?
        let sourceURL: String?
        let sourceLabel: String?

        enum CodingKeys: String, CodingKey {
            case headline, takeaways, excerpt, situation, caution, sources
            case explanation = "why_this"
            case sourceURL = "source_url", sourceLabel = "source_label"
        }

        var validSources: [Source] {
            if let sources, !sources.isEmpty { return Array(Set(sources)).sorted { ($0.number ?? 0) < ($1.number ?? 0) } }
            guard let sourceURL else { return [] }
            return [Source(number: 0, label: sourceLabel, url: sourceURL)]
        }
    }

    struct Source: Decodable, Hashable {
        let number: Int?
        let label: String?
        let url: String

        enum CodingKeys: String, CodingKey { case label, url; case number = "n" }

        var safeURL: URL? {
            guard let link = URL(string: url), link.host != nil, link.scheme?.lowercased() == "https",
                  link.user == nil, link.password == nil else { return nil }
            return link
        }
    }
}

private struct AlphaNotifications: View {
    let token: String
    let chinese: Bool
    let onUnauthorized: () -> Void
    @State private var items: [Notice] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            if loading && items.isEmpty { ProgressView() }
            if let error {
                Text(error).foregroundStyle(.secondary)
                Button(chinese ? "重试" : "Try again") { Task { await load() } }
            } else if items.isEmpty && !loading {
                Text(chinese ? "暂无通知" : "No notifications yet").foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                NavigationLink {
                    AlphaNotificationDetail(notice: item, token: token, chinese: chinese, onUnauthorized: onUnauthorized)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline)
                        Text(item.body).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    }
                    .padding(.vertical, 5)
                }
            }
        }
        .navigationTitle(chinese ? "通知记录" : "Notification history")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let reply: Reply = try await AlphaAPI().get("/notifications?limit=30", token: token)
            items = reply.items
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct Reply: Decodable { let items: [Notice] }
    struct Notice: Decodable, Identifiable { let id: String; let title: String; let body: String }
}


private struct AlphaNotificationDetail: View {
    let notice: AlphaNotifications.Notice
    let token: String
    let chinese: Bool
    let onUnauthorized: () -> Void
    @State private var detail: Detail?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(detail?.content ?? notice.body).textSelection(.enabled)
                if let error {
                    Text(error).font(.subheadline).foregroundStyle(.secondary)
                    Button(chinese ? "重试" : "Try again") { Task { await load() } }
                }
            }
            .padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Alpha0Style.canvas.ignoresSafeArea())
        .navigationTitle(detail?.title ?? notice.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: notice.id) { await load() }
    }

    private func load() async {
        error = nil
        guard let id = notice.id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) else { return }
        do {
            detail = try await AlphaAPI().get("/notifications/\(id)", token: token)
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct Detail: Decodable { let title: String?; let content: String? }
}
