import GoogleSignIn
import SwiftUI
import UIKit
#if NURI_PRO
import AuthenticationServices
import CryptoKit
#endif

@MainActor
enum AlphaGoogleSignIn {
    private struct Configuration {
        let clientID: String
        let serverClientID: String
        let callbackScheme: String

        init?(bundle: Bundle) {
            guard bundle.bundleIdentifier == AlphaUpdateCheck.bundleID,
                  let clientID = bundle.object(forInfoDictionaryKey: "GIDClientID") as? String,
                  let serverClientID = bundle.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
                  clientID != serverClientID,
                  Self.validClientID(clientID),
                  Self.validClientID(serverClientID),
                  let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
            else { return nil }

            let scheme = clientID.split(separator: ".").reversed().joined(separator: ".")
            let schemes = types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
            guard schemes.contains(scheme) else { return nil }

            self.clientID = clientID
            self.serverClientID = serverClientID
            self.callbackScheme = scheme
        }

        private static func validClientID(_ value: String) -> Bool {
            value.range(
                of: #"^[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com$"#,
                options: .regularExpression
            ) != nil
        }
    }

    private static let configuration = Configuration(bundle: .main)

    static var isConfigured: Bool { configuration != nil }

    static func handle(_ url: URL) -> Bool {
        guard let configuration, url.scheme == configuration.callbackScheme else { return false }
        return GIDSignIn.sharedInstance.handle(url)
    }

    static func requestCredential() async throws -> String? {
        guard let configuration, let presenter = presentationController() else { throw SignInError.unavailable }

        let sdk = GIDSignIn.sharedInstance
        sdk.configuration = GIDConfiguration(clientID: configuration.clientID, serverClientID: configuration.serverClientID)
        // Each explicit sign-in starts an interactive chooser. Only the Nuri
        // bearer is stored by AlphaSession, never a Google token or profile.
        sdk.signOut()
        defer { sdk.signOut() }

        let result: GIDSignInResult
        do {
            result = try await sdk.signIn(withPresenting: presenter)
        } catch let error as GIDSignInError where error.code == .canceled {
            // Google's explicit user-cancel error is a quiet return.
            return nil
        } catch {
            try Task.checkCancellation()
            throw SignInError.failed
        }

        try Task.checkCancellation()
        guard let credential = result.user.idToken?.tokenString,
              (20...8000).contains(credential.count),
              credential.split(separator: ".").count == 3 else {
            throw SignInError.failed
        }
        return credential
    }

    private static func presentationController() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        guard var controller = keyWindow?.rootViewController else { return nil }
        while let presented = controller.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller
    }

    private enum SignInError: LocalizedError {
        case unavailable
        case failed

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return AlphaLanguage.text("Google 登录暂时不可用，请用邮箱登录。", "Google sign-in is unavailable. Try signing in with email.")
            case .failed:
                return AlphaLanguage.text("Google 登录没有成功，请再试一次。", "Google sign-in didn't finish. Please try again.")
            }
        }
    }
}

struct AlphaGoogleButton: View {
    @ObservedObject var session: AlphaSession
    let chinese: Bool
    let disabled: Bool
    let onBusyChange: (Bool) -> Void
    var onSignedIn: () -> Void = {}

    @State private var task: Task<Void, Never>?
    @State private var errorMessage: String?

    #if NURI_PRO
    @State private var appleAvailable = false
    #endif

    var body: some View {
        Group {
            #if NURI_PRO
            if appleAvailable || AlphaGoogleSignIn.isConfigured { providers }
            #else
            if AlphaGoogleSignIn.isConfigured { providers }
            #endif
        }
        #if NURI_PRO
        .task {
            let available = await AppleAccountAuthorization.isEnabled()
            if !Task.isCancelled { appleAvailable = available }
        }
        #endif
    }

    private var providers: some View {
        VStack(spacing: 8) {
            Text(AlphaEntryStyle.copy("或使用以下方式登录", "或使用以下方式登入", "Or sign in with", chinese: chinese))
                .font(.footnote).foregroundStyle(AlphaEntryStyle.secondary)
            #if NURI_PRO
            if appleAvailable {
                NativeAppleButton { begin(apple: true) }
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .disabled(disabled || task != nil)
                    .accessibilityIdentifier("apple-signin-native-button")
            }
            #endif
            if AlphaGoogleSignIn.isConfigured {
                Button(action: { begin() }) {
                    HStack(spacing: 10) {
                        if task != nil {
                            ProgressView()
                        } else {
                            Image("AlphaGoogleLogo")
                                .resizable().scaledToFit()
                                .frame(width: 20, height: 20)
                                .accessibilityHidden(true)
                        }
                        Text(AlphaEntryStyle.copy("使用 Google 登录", "使用 Google 登入", "Sign in with Google", chinese: chinese))
                            .font(.system(size: 16)).foregroundStyle(AlphaEntryStyle.ink)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(disabled || task != nil)
                .accessibilityIdentifier("google-signin-native-button")
            }
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    .accessibilityIdentifier("google-signin-error")
            }
        }
        .frame(maxWidth: .infinity)
        .onDisappear { task?.cancel() }
    }

    private func begin(apple: Bool = false) {
        guard !disabled, task == nil else { return }
        onBusyChange(true)
        errorMessage = nil
        task = Task { @MainActor in
            defer {
                task = nil
                onBusyChange(false)
            }
            do {
                #if NURI_PRO
                if apple {
                    do {
                        try await session.signInWithApple()
                        onSignedIn()
                    } catch AlphaAPIError.http(_, "APPLE_ACCOUNT_LINK_REQUIRED") {
                        errorMessage = AlphaEntryStyle.copy(
                            "请先用原登录方式登录，再到「账号与安全」绑定 Apple。",
                            "請先用原登入方式登入，再到「帳號與安全」綁定 Apple。",
                            "Sign in with your existing method, then link Apple in Account & security.", chinese: chinese)
                    } catch is CancellationError {
                    } catch {
                        errorMessage = AlphaLanguage.text("Apple 登录未完成，请重试。", "Apple sign-in didn't finish. Please try again.")
                    }
                    return
                }
                #endif
                if try await session.signInWithGoogle() { onSignedIn() }
            } catch AlphaAPIError.unauthorized {
                errorMessage = AlphaLanguage.text("Google 登录没有成功，请再试一次。", "Google sign-in didn't finish. Please try again.")
            } catch AlphaAPIError.http(503, "GOOGLE_SIGNIN_UNAVAILABLE") {
                errorMessage = AlphaLanguage.text("Google 登录暂时不可用，请用邮箱登录。", "Google sign-in is unavailable. Try signing in with email.")
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

#if NURI_PRO
private struct NativeAppleButton: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: .black)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: ASAuthorizationAppleIDButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
    }
}

struct AppleAccountCredential: Encodable, Sendable {
    let identity_token: String
    let authorization_code: String
    let nonce: String
    let first_name: String?
    let last_name: String?
    let language: String?
}

@MainActor
final class AppleAccountAuthorization: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    enum Purpose: String, Encodable { case signin, link, delete }
    static let shared = AppleAccountAuthorization()
    private var busy = false
    private var controller: ASAuthorizationController?
    private var anchor: UIWindow?
    private var state: String?
    private var pending: CheckedContinuation<ASAuthorizationAppleIDCredential, Error>?

    static func isEnabled() async -> Bool {
        struct Status: Decodable { let enabled: Bool }
        guard Bundle.main.bundleIdentifier == AlphaUpdateCheck.bundleID,
              let status: Status = try? await AlphaAPI().get("/auth/apple/status") else { return false }
        return status.enabled
    }

    // Credentials are single-use. The service binds its nonce to the requested
    // purpose and, for link/delete, the same authenticated account.
    func credential(for purpose: Purpose, token: String? = nil) async throws -> AppleAccountCredential {
        guard !busy, Bundle.main.bundleIdentifier == AlphaUpdateCheck.bundleID,
              (purpose == .signin ? token == nil : token?.isEmpty == false) else { throw CancellationError() }
        busy = true
        defer { busy = false }
        struct Challenge: Encodable { let purpose: Purpose }
        struct Response: Decodable { let nonce: String }
        let response: Response = try await AlphaAPI().send(
            "/auth/apple/challenge", token: token, timeout: 15, body: Challenge(purpose: purpose))
        try Task.checkCancellation()
        let nonce = response.nonce
        guard nonce.utf8.count == 43, nonce.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw AlphaAPIError.invalidResponse
        }
        let request = ASAuthorizationAppleIDProvider().createRequest()
        if purpose != .delete { request.requestedScopes = [.email, .fullName] }
        request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
        let requestState = UUID().uuidString
        request.state = requestState
        let result: ASAuthorizationAppleIDCredential = try await withCheckedThrowingContinuation { continuation in
            let auth = ASAuthorizationController(authorizationRequests: [request])
            auth.delegate = self
            auth.presentationContextProvider = self
            controller = auth
            anchor = window
            state = requestState
            pending = continuation
            auth.performRequests()
        }
        try Task.checkCancellation()
        guard let tokenData = result.identityToken, let identity = String(data: tokenData, encoding: .utf8),
              (20...8000).contains(identity.utf8.count), identity.split(separator: ".").count == 3,
              let codeData = result.authorizationCode, let code = String(data: codeData, encoding: .utf8),
              (1...4096).contains(code.utf8.count) else { throw AlphaAPIError.invalidResponse }
        func name(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return String(value.prefix(80))
        }
        return AppleAccountCredential(identity_token: identity, authorization_code: code, nonce: nonce,
                                      first_name: name(result.fullName?.givenName), last_name: name(result.fullName?.familyName),
                                      language: purpose == .signin ? AlphaLanguage.serverCode : nil)
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    func authorizationController(controller auth: ASAuthorizationController, didCompleteWithAuthorization authResult: ASAuthorization) {
        guard controller === auth else { return }
        guard let credential = authResult.credential as? ASAuthorizationAppleIDCredential,
              let state, credential.state == state else { finish(.failure(AlphaAPIError.invalidResponse)); return }
        finish(.success(credential))
    }

    func authorizationController(controller auth: ASAuthorizationController, didCompleteWithError error: Error) {
        guard controller === auth else { return }
        if (error as? ASAuthorizationError)?.code == .canceled {
            finish(.failure(CancellationError()))
        } else {
            finish(.failure(AlphaAPIError.invalidResponse))
        }
    }

    private func finish(_ result: Result<ASAuthorizationAppleIDCredential, Error>) {
        let continuation = pending
        pending = nil
        controller = nil
        anchor = nil
        state = nil
        continuation?.resume(with: result)
    }
}
#endif
