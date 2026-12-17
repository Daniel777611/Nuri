import GoogleSignIn
import SwiftUI
import UIKit

@MainActor
enum AlphaGoogleSignIn {
    private struct Configuration {
        let clientID: String
        let serverClientID: String
        let callbackScheme: String

        init?(bundle: Bundle) {
            guard bundle.bundleIdentifier == "com.ordashtech.nuri.alpha0",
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

    var body: some View {
        if AlphaGoogleSignIn.isConfigured {
            VStack(spacing: 8) {
                Text(AlphaEntryStyle.copy("或使用以下方式登录", "或使用以下方式登入", "Or sign in with", chinese: chinese))
                    .font(.footnote).foregroundStyle(AlphaEntryStyle.secondary)
                Button(action: begin) {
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
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                        .accessibilityIdentifier("google-signin-error")
                }
            }
            .frame(maxWidth: .infinity)
            .onDisappear { task?.cancel() }
        }
    }

    private func begin() {
        guard !disabled, task == nil else { return }
        onBusyChange(true)
        errorMessage = nil
        task = Task { @MainActor in
            defer {
                task = nil
                onBusyChange(false)
            }
            do {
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
