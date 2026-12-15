import CoreText
import SwiftUI
import UIKit

enum AlphaWelcomeFont {
    private static let regularName = register("AlphaWelcomeFontRegular")
    private static let mediumName = register("AlphaWelcomeFontMedium")

    static func font(size: CGFloat, medium: Bool, simplified: Bool) -> Font {
        if simplified, let name = (medium ? mediumName : regularName) {
            return .custom(name, fixedSize: size)
        }
        return .system(size: size, weight: medium ? .medium : .regular)
    }

    private static func register(_ name: String) -> String? {
        guard let data = NSDataAsset(name: name)?.data,
              let provider = CGDataProvider(data: data as CFData),
              let font = CGFont(provider), let registeredName = font.postScriptName,
              CTFontManagerRegisterGraphicsFont(font, nil) else { return nil }
        return registeredName as String
    }
}

struct AlphaRegister: View {
    @ObservedObject var session: AlphaSession
    let chinese: Bool
    let switchToLogin: () -> Void

    @AppStorage("swiftAlpha.pending-verification.email") private var pendingEmail = ""
    @AppStorage("swiftAlpha.pending-verification.resend-at") private var resendAt = 0.0
    @State private var nickname = ""
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var busy = false
    @State private var googleBusy = false
    @State private var error: String?
    @State private var notice: String?
    @State private var request: Task<Void, Never>?

    private let api = AlphaAPI()

    var body: some View {
        AlphaEntryFrame(title: pendingEmail.isEmpty
                        ? AlphaEntryStyle.copy("创建账号", "建立帳號", "Create account", chinese: chinese)
                        : AlphaEntryStyle.copy("验证邮箱", "驗證電子郵件", "Verify email", chinese: chinese)) {
            if pendingEmail.isEmpty { createAccount }
            else { verifyEmail }
        }
        .onDisappear { request?.cancel() }
    }

    private var createAccount: some View {
        VStack(alignment: .leading, spacing: 20) {
            AlphaEntryTabs(chinese: chinese, registering: true, disabled: busy || googleBusy, switchTab: switchToLogin)
            Text(text("从一次轻松的对话开始。", "Start with a lighter conversation."))
                .font(AlphaEntryStyle.bodyFont())
            VStack(alignment: .leading, spacing: 16) {
                AlphaEntryField(text("称呼", "Your name")) {
                    TextField(text("希望 Nuri 怎么称呼你？", "What should Nuri call you?"), text: $nickname)
                        .textContentType(.nickname).accessibilityIdentifier("register-nickname")
                }
                AlphaEntryField(text("邮箱", "Email")) {
                    TextField("parent@example.com", text: $email)
                        .keyboardType(.emailAddress).textContentType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("register-email")
                }
                AlphaEntryField(text("密码", "Password")) {
                    SecureField(text("至少 6 位", "At least 6 characters"), text: $password)
                        .textContentType(.newPassword).submitLabel(.go).onSubmit(register)
                        .accessibilityIdentifier("register-password")
                }
            }
            .disabled(busy || googleBusy)
            Text(text("继续前可查看隐私说明。AI 选择与账号注册分开，可随时在“隐私与 AI”更改。",
                      "You can review the privacy policy before continuing. Your AI choice is separate from account registration and can be changed in Privacy & AI."))
                .font(.system(size: 12)).foregroundStyle(AlphaEntryStyle.secondary)
            messages
            AlphaEntryButton(text("创建账号", "Create account"), busy: busy, action: register)
                .disabled(busy || googleBusy || !registrationReady)
                .accessibilityIdentifier("register-next-btn")
            AlphaGoogleButton(session: session, chinese: chinese, disabled: busy || googleBusy, onBusyChange: { busy in
                googleBusy = busy
                if busy { error = nil; notice = nil }
            }, onSignedIn: { password = "" })
        }
        .accessibilityIdentifier("register-step-account")
    }

    private var verifyEmail: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(text("我们已向 \(pendingEmail) 发送了 6 位验证码，10 分钟内有效。",
                      "We sent a 6-digit code to \(pendingEmail). It expires in 10 minutes."))
                .font(.system(size: 16))
            AlphaEntryField(text("验证码", "Verification code")) {
                TextField(text("6 位验证码", "6-digit code"), text: $code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode).disabled(busy)
                    .onChange(of: code) { value in
                        let cleaned = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
                        if value != cleaned { code = cleaned }
                    }
                    .onSubmit(verify)
                    .accessibilityIdentifier("verify-code")
            }
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                let remaining = max(0, Int(ceil(resendAt - clock.date.timeIntervalSince1970)))
                Button(remaining == 0
                       ? text("重新发送验证码", "Resend code")
                       : text("\(remaining) 秒后可重新发送", "Resend in \(remaining)s"), action: resend)
                    .disabled(busy || remaining > 0)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("verify-resend")
            }
            messages
            AlphaEntryButton(text("验证并继续", "Verify and continue"), busy: busy, action: verify)
                .disabled(busy || code.count != 6)
                .accessibilityIdentifier("verify-submit-btn")
            Button(text("换一个邮箱", "Use a different email")) {
                pendingEmail = ""
                resendAt = 0
                code = ""
                error = nil
                notice = nil
            }
            .buttonStyle(.plain).disabled(busy)
            .foregroundStyle(AlphaEntryStyle.secondary)
            .frame(minHeight: 44)
        }
        .accessibilityIdentifier("verify-email-step")
    }

    @ViewBuilder private var messages: some View {
        if let error {
            Text(error)
                .foregroundStyle(Color(red: 154 / 255, green: 96 / 255, blue: 106 / 255))
                .font(.system(size: 13))
                .accessibilityIdentifier("alpha0-registration-error")
        }
        if let notice { Text(notice).foregroundStyle(AlphaEntryStyle.secondary).font(.system(size: 13)) }
    }

    private var registrationReady: Bool {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^\S+@\S+\.\S+$"#, options: .regularExpression) != nil && password.count >= 6
    }

    private func register() {
        guard !googleBusy, registrationReady, session.token == nil else { return }
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.unicodeScalars.count > 8 && name.range(of: #"\p{Han}"#, options: .regularExpression) != nil {
            error = text("含中文的称呼最多 8 个字。", "Names containing Chinese characters can have up to 8 characters.")
            return
        }
        guard password.utf8.count <= 72 else {
            error = text("密码太长，请缩短后重试。", "Your password is too long. Use a shorter password.")
            return
        }
        let payload = SignUp(
            nickname: name, email: email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            password: password, language: AlphaLanguage.serverCode
        )
        run {
            let result: SignUpResponse = try await api.send("/auth/register", body: payload)
            try Task.checkCancellation()
            guard result.verificationRequired, !result.email.isEmpty, session.token == nil else {
                throw AlphaAPIError.invalidResponse
            }
            pendingEmail = result.email
            resendAt = Date().timeIntervalSince1970 + Double(max(0, result.resendAfter))
            password = ""
        }
    }

    private func verify() {
        guard code.count == 6, !pendingEmail.isEmpty, session.token == nil else { return }
        let enteredEmail = pendingEmail
        let enteredCode = code
        run {
            do {
                try await session.verify(email: enteredEmail, code: enteredCode)
                pendingEmail = ""
                resendAt = 0
            } catch AlphaAPIError.http(400, "EMAIL_ALREADY_VERIFIED") {
                pendingEmail = ""
                resendAt = 0
                switchToLogin()
            } catch {
                if case AlphaAPIError.http(_, let detail) = error, detail == "CODE_EXPIRED" || detail == "CODE_LOCKED" {
                    code = ""
                }
                throw error
            }
        }
    }

    private func resend() {
        guard Date().timeIntervalSince1970 >= resendAt, !pendingEmail.isEmpty, session.token == nil else { return }
        let payload = ResendCode(email: pendingEmail, language: AlphaLanguage.serverCode)
        run {
            let result: ResendResponse = try await api.send("/auth/resend-verification", body: payload)
            try Task.checkCancellation()
            guard result.ok, pendingEmail == payload.email else { throw AlphaAPIError.invalidResponse }
            resendAt = Date().timeIntervalSince1970 + Double(max(0, result.resendAfter))
            code = ""
            notice = text("新的验证码已发送。", "A new verification code was sent.")
        }
    }

    private func run(_ action: @MainActor @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        notice = nil
        request = Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                self.error = message(for: error)
            }
        }
    }

    private func message(for error: Error) -> String {
        if case AlphaAPIError.http(let status, let detail) = error {
            switch detail {
            case "EMAIL_ALREADY_REGISTERED": return text("该邮箱已注册，请直接登录。", "This email is already registered. Please log in.")
            case "CHINESE_DISPLAY_NAME_TOO_LONG": return text("含中文的称呼最多 8 个字。", "Names containing Chinese characters can have up to 8 characters.")
            case "CODE_LOCKED": return text("错误次数过多，请重新获取验证码。", "Too many attempts. Request another code.")
            case "CODE_RATE_LIMITED": return text("发送太频繁，请稍后再试。", "Too many code requests. Try again shortly.")
            case "MAILBOX_UNDELIVERABLE": return text("这个邮箱无法接收邮件，请检查拼写。", "This mailbox cannot receive mail. Check the spelling.")
            case "MAILBOX_DISPOSABLE": return text("请使用常用邮箱，不支持临时邮箱。", "Use a regular email address. Temporary mailboxes are unsupported.")
            case "MAILBOX_INVALID": return text("邮箱格式不正确。", "Enter a valid email address.")
            case "MAIL_SEND_FAILED": return text("验证邮件发送失败，请稍后重试。", "The verification email could not be sent. Please try again.")
            default:
                if status == 409 && pendingEmail.isEmpty {
                    return text("该邮箱已注册，请直接登录。", "This email is already registered. Please log in.")
                }
            }
        }
        return error.localizedDescription
    }

    private func text(_ simplified: String, _ english: String) -> String {
        chinese ? simplified : english
    }

    private struct SignUp: Encodable, Sendable {
        let nickname: String
        let email: String
        let password: String
        let language: String
    }

    private struct SignUpResponse: Decodable {
        let verificationRequired: Bool
        let email: String
        let resendAfter: Int

        enum CodingKeys: String, CodingKey {
            case verificationRequired = "verification_required"
            case email
            case resendAfter = "resend_after"
        }
    }

    private struct ResendCode: Encodable, Sendable {
        let email: String
        let language: String
    }

    private struct ResendResponse: Decodable {
        let ok: Bool
        let resendAfter: Int

        enum CodingKeys: String, CodingKey {
            case ok
            case resendAfter = "resend_after"
        }
    }
}

enum AlphaEntryStyle {
    static let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    static let secondary = Color(red: 112 / 255, green: 106 / 255, blue: 116 / 255)
    static let coral = Color(red: 235 / 255, green: 129 / 255, blue: 131 / 255)
    static let message = Color(red: 1, green: 248 / 255, blue: 241 / 255).opacity(0.76)
    static let composer = Color(red: 1, green: 249 / 255, blue: 245 / 255).opacity(0.90)
    static let outline = Color(red: 93 / 255, green: 80 / 255, blue: 96 / 255).opacity(0.18)
    static let scrim = Color(red: 48 / 255, green: 40 / 255, blue: 66 / 255).opacity(0.14)

    static func copy(_ simplified: String, _ traditional: String, _ english: String, chinese: Bool) -> String {
        guard chinese else { return english }
        return AlphaLanguage.serverCode == "zh-TW" ? traditional : simplified
    }

    static func bodyFont(size: CGFloat = 16, medium: Bool = false) -> Font {
        AlphaWelcomeFont.font(size: size, medium: medium, simplified: AlphaLanguage.serverCode == "zh-CN")
    }
}

struct AlphaEntryFrame<Content: View>: View {
    let title: String
    var onBack: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(AlphaLanguage.text("返回", "Back"))
                }
                Text(title).font(AlphaEntryStyle.bodyFont(size: 20, medium: true))
                    .foregroundStyle(AlphaEntryStyle.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(minHeight: 44)

            GeometryReader { bounds in
                ScrollView(showsIndicators: false) {
                    content
                        .padding(24)
                        .frame(maxWidth: 500)
                        .background {
                            RoundedRectangle(cornerRadius: 28)
                                .fill(.ultraThinMaterial)
                                .overlay { RoundedRectangle(cornerRadius: 28).fill(AlphaEntryStyle.message) }
                        }
                        .shadow(color: AlphaEntryStyle.ink.opacity(0.10), radius: 18, y: 5)
                        .padding(24)
                        .frame(maxWidth: .infinity, minHeight: bounds.size.height)
                }
            }
        }
        .foregroundStyle(AlphaEntryStyle.ink)
        .background {
            GeometryReader { bounds in
                Image("AlphaRoom")
                    .resizable()
                    .scaledToFill()
                    .frame(width: bounds.size.width, height: bounds.size.height)
                    .clipped()
                    .overlay(AlphaEntryStyle.scrim)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

struct AlphaEntryTabs: View {
    let chinese: Bool
    let registering: Bool
    let disabled: Bool
    let switchTab: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            tab(AlphaEntryStyle.copy("登录", "登入", "Log in", chinese: chinese), active: !registering)
                .accessibilityIdentifier("auth-tab-login")
            tab(AlphaEntryStyle.copy("创建账号", "建立帳號", "Create account", chinese: chinese), active: registering)
                .accessibilityIdentifier("auth-tab-register")
        }
        .frame(height: 44)
    }

    private func tab(_ title: String, active: Bool) -> some View {
        Button {
            if !active { switchTab() }
        } label: {
            VStack(spacing: 8) {
                Text(title).font(.system(size: 16))
                    .foregroundStyle(active ? AlphaEntryStyle.ink : AlphaEntryStyle.secondary)
                Rectangle().fill(active ? AlphaEntryStyle.ink : .clear).frame(width: 64, height: 2)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct AlphaEntryField<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(AlphaEntryStyle.bodyFont()).foregroundStyle(AlphaEntryStyle.secondary)
            content.font(.system(size: 16))
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .background(AlphaEntryStyle.composer, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(AlphaEntryStyle.outline) }
        }
    }
}

struct AlphaEntryButton: View {
    @Environment(\.isEnabled) private var enabled
    let label: String
    let busy: Bool
    let action: () -> Void

    init(_ label: String, busy: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.busy = busy
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                if busy { ProgressView().tint(.white) }
                else { Text(label).font(AlphaEntryStyle.bodyFont(medium: true)).multilineTextAlignment(.center) }
            }
            .padding(.horizontal, 14)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(AlphaEntryStyle.coral, in: Capsule())
            .opacity(enabled ? 1 : 0.5)
            .shadow(color: AlphaEntryStyle.ink.opacity(0.12), radius: 9, y: 4)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 278)
        .frame(maxWidth: .infinity)
    }
}
