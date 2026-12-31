import Combine
import Foundation
import Security

struct AlphaUser: Decodable, Equatable {
    let id: String
    let email: String
    let nickname: String?
    let city: String?
    let onboardingCompleted: Bool?
    let language: String?
    let avatarURL: String?
    let photoURL: String?
    let picture: String?
    #if NURI_PRO
    let appleLinked: Bool?
    #endif

    enum CodingKeys: String, CodingKey {
        case id, email, nickname, city, language, picture
        case onboardingCompleted = "onboarding_completed"
        case avatarURL = "avatar_url"
        case photoURL = "photo_url"
        #if NURI_PRO
        case appleLinked = "apple_sign_in_linked"
        #endif
    }

    var profilePhotoURL: URL? {
        for candidate in [avatarURL, photoURL, picture].compactMap({ $0 }) {
            if let parts = URLComponents(string: candidate),
               parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
               parts.user == nil, parts.password == nil, let url = parts.url {
                return url
            }
        }
        return nil
    }
}

private struct AlphaAuthResponse: Decodable {
    let accessToken: String
    let tokenType: String
    let user: AlphaUser

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case user
    }
}

private enum AlphaSignInError: LocalizedError {
    case badCredentials
    case secureStorage

    var errorDescription: String? {
        switch self {
        case .badCredentials:
            return AlphaLanguage.text("邮箱或密码错误。", "The email address or password is incorrect.")
        case .secureStorage:
            return AlphaLanguage.text("无法访问本机的安全登录凭据，请解锁设备后重试。", "Could not access the secure sign-in storage. Unlock your device and try again.")
        }
    }
}

@MainActor
final class AlphaSession: ObservableObject {
    @Published private(set) var token: String? {
        didSet {
            #if !NURI_PUBLIC
            AlphaVoiceAccess.shared.bind(userID: user?.id, token: token, language: user?.language)
            #endif
        }
    }
    @Published private(set) var user: AlphaUser?
    @Published private(set) var isRestoring = true
    @Published private(set) var restorationError: String?
    @Published private(set) var isSigningOut = false

    private let api = AlphaAPI()
    private let keychain = AlphaTokenKeychain()
    private var generation = 0
    private var isProviderSignInRunning = false

    func restore() async {
        guard token == nil, !isSigningOut else { return }
        generation += 1
        let current = generation
        isRestoring = true
        restorationError = nil
        defer { if current == generation { isRestoring = false } }

        var restoringToken: String?
        do {
            guard let saved = try keychain.read() else { return }
            restoringToken = saved
            let identity: AlphaUser = try await api.get("/auth/me", token: saved)
            try checkCurrent(current)
            guard !identity.id.isEmpty else { throw AlphaAPIError.invalidResponse }
            user = identity
            token = saved
            AlphaPush.shared.setSession(userID: identity.id, token: saved, locale: identity.language)
        } catch AlphaAPIError.unauthorized {
            guard current == generation, !Task.isCancelled else { return }
            if let restoringToken { AlphaPush.shared.expireSession(token: restoringToken) }
            do { try keychain.remove() }
            catch { restorationError = error.localizedDescription }
        } catch is CancellationError {
            return
        } catch {
            guard current == generation, !Task.isCancelled else { return }
            // Network, service, permission, and secure storage failures can be retried.
            // A rejected bearer (401) is the only reason to discard a saved session.
            restorationError = error.localizedDescription
        }
    }

    func signIn(email: String, password: String) async throws {
        struct Credentials: Encodable, Sendable {
            let email: String
            let password: String
            let language: String
        }
        let credentials = Credentials(
            email: normalizedEmail(email), password: password, language: AlphaLanguage.serverCode
        )
        try await authenticate("/auth/login", body: credentials)
    }

    func signInWithGoogle() async throws -> Bool {
        guard token == nil, !isRestoring, !isSigningOut, !isProviderSignInRunning else { throw CancellationError() }
        isProviderSignInRunning = true
        let current = generation
        defer { isProviderSignInRunning = false }
        guard let credential = try await AlphaGoogleSignIn.requestCredential() else { return false }
        try checkCurrent(current)

        struct GoogleCredential: Encodable, Sendable {
            let credential: String
            let language: String
        }
        try await authenticate("/auth/google", provider: true, body: GoogleCredential(credential: credential, language: AlphaLanguage.serverCode))
        return true
    }

    #if NURI_PRO
    func signInWithApple() async throws {
        guard token == nil, !isRestoring, !isSigningOut, !isProviderSignInRunning else { throw CancellationError() }
        isProviderSignInRunning = true
        let current = generation
        defer { isProviderSignInRunning = false }
        let credential = try await AppleAccountAuthorization.shared.credential(for: .signin)
        try checkCurrent(current)
        try await authenticate("/auth/apple", provider: true, body: credential)
    }
    #endif

    func verify(email: String, code: String) async throws {
        struct EmailCode: Encodable, Sendable {
            let email: String
            let code: String
        }
        let body = EmailCode(email: normalizedEmail(email), code: code.trimmingCharacters(in: .whitespacesAndNewlines))
        try await authenticate("/auth/verify-email", body: body)
    }

    func signOut() async throws {
        guard !isSigningOut else { throw CancellationError() }
        generation += 1
        let current = generation
        isRestoring = false
        isSigningOut = true
        defer { isSigningOut = false }

        let currentToken = token
        #if !NURI_PUBLIC
        AlphaVoiceAccess.shared.bind(userID: nil, token: nil, language: nil)
        #endif
        do {
            if let currentToken {
                try await AlphaPush.shared.prepareSignOut(token: currentToken)
                try checkCurrent(current)
            }
            try keychain.remove()
        } catch {
            if let user, let currentToken, token == currentToken {
                #if !NURI_PUBLIC
                AlphaVoiceAccess.shared.bind(userID: user.id, token: currentToken, language: user.language)
                #endif
                AlphaPush.shared.setSession(userID: user.id, token: currentToken, locale: user.language)
            }
            throw error
        }
        AlphaPush.shared.setSession(userID: nil, token: nil, locale: nil)
        token = nil
        user = nil
        restorationError = nil
    }

    static func requireCurrentAccount(token: String) throws {
        try Task.checkCancellation()
        guard !token.isEmpty, try AlphaTokenKeychain().read() == token else { throw CancellationError() }
    }

    func updateIdentity(_ identity: AlphaUser, expectedToken: String) {
        guard token == expectedToken, user?.id == identity.id else { return }
        user = identity
        #if !NURI_PUBLIC
        if !isSigningOut { AlphaVoiceAccess.shared.bind(userID: identity.id, token: token, language: identity.language) }
        #endif
        if !isSigningOut { AlphaPush.shared.setSession(userID: identity.id, token: expectedToken, locale: identity.language) }
    }

    func expireIfCurrent(_ capturedToken: String) throws {
        guard token == capturedToken else { return }
        generation += 1
        AlphaPush.shared.expireSession(token: capturedToken)
        token = nil
        user = nil
        isRestoring = false
        restorationError = nil
        do { try keychain.remove() }
        catch {
            restorationError = error.localizedDescription
            throw error
        }
    }

    private func authenticate(_ route: String, provider: Bool = false, body: some Encodable & Sendable) async throws {
        guard token == nil, !isSigningOut, isProviderSignInRunning == provider else { throw CancellationError() }
        generation += 1
        let current = generation
        isRestoring = false
        restorationError = nil

        let response: AlphaAuthResponse
        do {
            response = try await api.send(route, body: body)
        } catch AlphaAPIError.unauthorized where route == "/auth/login" {
            try checkCurrent(current)
            throw AlphaSignInError.badCredentials
        } catch {
            try checkCurrent(current)
            throw error
        }

        try checkCurrent(current)
        guard response.tokenType.lowercased() == "bearer", !response.accessToken.isEmpty,
              !response.user.id.isEmpty else { throw AlphaAPIError.invalidResponse }
        let identity: AlphaUser
        do {
            identity = try await api.get("/auth/me", token: response.accessToken)
        } catch {
            try checkCurrent(current)
            throw error
        }
        try checkCurrent(current)
        guard identity.id == response.user.id else { throw AlphaAPIError.invalidResponse }

        try keychain.write(response.accessToken)
        do {
            guard try keychain.read() == response.accessToken else { throw AlphaSignInError.secureStorage }
        } catch {
            try? keychain.remove()
            throw error
        }
        user = identity
        token = response.accessToken
        AlphaPush.shared.setSession(userID: identity.id, token: response.accessToken, locale: identity.language)
    }

    private func checkCurrent(_ captured: Int) throws {
        try Task.checkCancellation()
        guard generation == captured else { throw CancellationError() }
    }

    private func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

private struct AlphaTokenKeychain {
    // Reuse this signed app's Expo SecureStore slot. No shared access group
    // or fallback to another channel when there is no saved session.
    private var item: [String: Any] {
        #if NURI_PUBLIC
        let key = Data("com.ordashtech.nuri.nativelab.v1.auth_token".utf8)
        let service = "com.ordashtech.nuri.nativelab.credentials.v1:no-auth"
        #else
        let key = Data("com.ordashtech.nuri.alpha.testing.v1.auth_token".utf8)
        let service = "com.ordashtech.nuri.alpha.testing.credentials.v1:no-auth"
        #endif
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrGeneric as String: key,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func read() throws -> String? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else {
            throw AlphaSignInError.secureStorage
        }
        // Malformed or empty legacy JSON is signed out, as in RN. Never send
        // unparsed bytes or consult a second credential if this slot is empty.
        guard let token = try? JSONDecoder().decode(String.self, from: data),
              !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return token
    }

    func write(_ token: String) throws {
        let attributes = [kSecValueData as String: try JSONEncoder().encode(token)]
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = item.merging(attributes) { existing, _ in existing }
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(newItem as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AlphaSignInError.secureStorage }
    }

    func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AlphaSignInError.secureStorage
        }
    }
}
