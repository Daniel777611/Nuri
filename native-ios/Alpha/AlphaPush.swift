import Combine
import Foundation
import Security
import UIKit
import UserNotifications

enum AlphaPushRoute: Hashable, Identifiable, Sendable {
    case notification(UUID)
    case nearby

    var id: String {
        switch self {
        case .notification(let id): return id.uuidString.lowercased()
        case .nearby: return "nearby-activities"
        }
    }

    static func read(_ payload: [AnyHashable: Any]) -> AlphaPushRoute? {
        if let raw = payload["notification_id"] as? String, let id = UUID(uuidString: raw) {
            return .notification(id)
        }
        let prefix = "/notifications/"
        guard let route = payload["route"] as? String, route.hasPrefix(prefix) else {
            return nil
        }
        let tail = String(route.dropFirst(prefix.count))
        if tail == "nearby-activities" { return .nearby }
        return UUID(uuidString: tail).map(AlphaPushRoute.notification)
    }
}

private enum AlphaPushEnvironment: String, Encodable {
    case sandbox
    case production
}

private enum AlphaPushPermission: String, Encodable {
    case notDetermined = "not_determined"
    case denied
    case authorized
    case provisional

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized: self = .authorized
        case .provisional, .ephemeral: self = .provisional
        case .denied: self = .denied
        case .notDetermined: self = .notDetermined
        @unknown default: self = .notDetermined
        }
    }

    var acceptsPush: Bool { self == .authorized || self == .provisional }
}

enum AlphaPushState: Equatable {
    case unavailable
    case waitingForSignIn
    case disabled
    case registering
    case registered

    var text: String {
        switch self {
        case .unavailable:
            return AlphaLanguage.text("暂时无法验证系统推送。", "Push registration is temporarily unavailable.")
        case .waitingForSignIn:
            return AlphaLanguage.text("登录后可接收系统推送。", "Sign in to receive push notifications.")
        case .disabled:
            return AlphaLanguage.text("系统通知已关闭。", "System notifications are off.")
        case .registering:
            return AlphaLanguage.text("正在登记系统推送。", "Registering for push notifications.")
        case .registered:
            return AlphaLanguage.text("已登记系统推送。", "Push notifications are registered.")
        }
    }
}

private enum AlphaPushError: LocalizedError {
    case cleanup
    case keychain
    case registrationRejected

    var errorDescription: String? {
        switch self {
        case .cleanup:
            return AlphaLanguage.text("尚未确认停止此设备的账号推送。请联网后重试退出登录。", "Could not confirm that account notifications stopped on this device. Reconnect and try signing out again.")
        case .keychain, .registrationRejected:
            return AlphaPushState.unavailable.text
        }
    }
}

@MainActor
final class AlphaPush: ObservableObject {
    static let shared = AlphaPush()
    nonisolated static let bundleID = AlphaUpdateCheck.bundleID

    @Published private(set) var status: AlphaPushState = .waitingForSignIn
    @Published private(set) var routeRevision = 0

    private struct Account: Equatable {
        let userID: String
        let token: String
        let locale: String
    }

    private struct PendingRoute {
        let route: AlphaPushRoute
        let ownerID: String?
    }

    private struct Device: Encodable, Equatable {
        let installationId: String
        let apnsToken: String
        let apnsEnvironment: AlphaPushEnvironment
        let bundleId = AlphaPush.bundleID
        let platform = "ios"
        let appVersion: String?
        let buildNumber: String?
        let locale: String
        let timeZone: String
        let permissionStatus: AlphaPushPermission

        enum CodingKeys: String, CodingKey {
            case locale, platform
            case installationId = "installation_id"
            case apnsToken = "apns_token"
            case apnsEnvironment = "apns_environment"
            case bundleId = "bundle_id"
            case appVersion = "app_version"
            case buildNumber = "build_number"
            case timeZone = "time_zone"
            case permissionStatus = "permission_status"
        }
    }

    private struct Registration: Decodable { let active: Bool }
    private struct Receipt: Decodable { let id: String }

    private let api = AlphaAPI()
    private let installation = AlphaPushInstallation()
    private let mayExistKey = "\(AlphaPush.bundleID).apns-registration-attempted"
    private var mayExist: Bool {
        get {
            if UserDefaults.standard.object(forKey: mayExistKey) != nil {
                return UserDefaults.standard.bool(forKey: mayExistKey)
            }
            // The previous Alpha app had no Swift flag. Keep cleanup on sign-out
            // or denied notification permission even before the first APNs callback.
            do { return try installation.read() != nil }
            catch { return true } // Retry, never rotate or delete an unreadable ID.
        }
        set { UserDefaults.standard.set(newValue, forKey: mayExistKey) }
    }

    private var environment: AlphaPushEnvironment? {
        guard Bundle.main.bundleIdentifier == Self.bundleID,
              let configured = Bundle.main.object(forInfoDictionaryKey: "NuriAPNSEnvironment") as? String
        else { return nil }
        return AlphaPushEnvironment(rawValue: configured)
    }

    private var account: Account?
    private var apnsToken: String?
    private var permission: AlphaPushPermission?
    private var permissionRevision = 0
    private var permissionTask: Task<Void, Never>?
    private var requestedPermission = false
    private var shouldRequestPermission = false
    private var registeredDevice: Device?
    private var pendingRoute: PendingRoute?
    private var lastRoute: (route: AlphaPushRoute, instant: Date)?
    private var syncTask: Task<Void, Never>?
    private var syncRequested = false
    private var suspendedToken: String?
    private var cleanupTask: Task<Void, Never>?

    private init() {}

    func setSession(userID: String?, token: String?, locale: String?) {
        let next: Account?
        if let userID, let token, !userID.isEmpty, !token.isEmpty {
            next = Account(userID: userID, token: token, locale: Self.preferredLanguage(locale))
        } else {
            next = nil
        }
        let previous = account
        guard previous != next || suspendedToken != nil else { return }

        if previous?.userID != next?.userID {
            if previous != nil {
                pendingRoute = nil
                lastRoute = nil
                clearDelivered()
                routeRevision += 1
            }
        }

        account = next
        suspendedToken = nil
        registeredDevice = nil
        if next == nil {
            shouldRequestPermission = false
            apnsToken = nil
            UIApplication.shared.unregisterForRemoteNotifications()
            status = environment == nil ? .unavailable : .waitingForSignIn
            return
        }

        if pendingRoute != nil { routeRevision += 1 }
        refreshPermission(requestIfNeeded: true)
        enqueueSync()
    }

    func refreshPermission(requestIfNeeded: Bool = false) {
        guard environment != nil else {
            status = .unavailable
            return
        }
        if requestIfNeeded && account != nil { shouldRequestPermission = true }
        guard permissionTask == nil else { return }

        permissionRevision += 1
        let revision = permissionRevision
        permissionTask = Task {
            defer { permissionTask = nil }
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            let request = shouldRequestPermission
            shouldRequestPermission = false
            if settings.authorizationStatus == .notDetermined, request, account != nil, !requestedPermission {
                requestedPermission = true
                _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
                settings = await center.notificationSettings()
            }
            guard !Task.isCancelled, revision == permissionRevision else { return }

            let current = AlphaPushPermission(settings.authorizationStatus)
            if permission != current { registeredDevice = nil }
            permission = current

            if current.acceptsPush, let account, suspendedToken != account.token {
                if registeredDevice == nil { status = .registering }
                UIApplication.shared.registerForRemoteNotifications()
            } else {
                if !current.acceptsPush {
                    UIApplication.shared.unregisterForRemoteNotifications()
                }
                status = current == .denied ? .disabled : (account == nil ? .waitingForSignIn : .disabled)
            }
            enqueueSync()
        }
    }

    func didRegister(_ data: Data) {
        guard environment != nil, let account, account.token != suspendedToken,
              permission?.acceptsPush == true, (16...128).contains(data.count) else { return }
        apnsToken = data.map { String(format: "%02x", $0) }.joined()
        enqueueSync()
    }

    func didFailToRegister() {
        guard let account, account.token != suspendedToken, permission?.acceptsPush == true else { return }
        if apnsToken == nil { status = .unavailable }
    }

    func prepareSignOut(token: String) async throws {
        guard suspendedToken == nil, account?.token == token else { throw CancellationError() }
        suspendedToken = token
        let running = syncTask
        await running?.value
        guard account?.token == token, suspendedToken == token else { throw CancellationError() }
        do {
            if mayExist {
                guard let id = try installation.read() else { throw AlphaPushError.keychain }
                try await api.delete("/mobile/push-devices/\(id)", token: token, timeout: 6)
                guard account?.token == token, suspendedToken == token else { throw CancellationError() }
                mayExist = false
            }
            UIApplication.shared.unregisterForRemoteNotifications()
            clearDelivered()
        } catch {
            if account?.token == token, suspendedToken == token {
                suspendedToken = nil
                enqueueSync()
            }
            if error is CancellationError { throw error }
            throw AlphaPushError.cleanup
        }
    }

    func expireSession(token: String) {
        // This path is only for a rejected bearer. Suppress local deliveries
        // immediately and give the old owner a bounded, memory-only cleanup.
        guard account == nil || account?.token == token else { return }
        let running = syncTask
        setSession(userID: nil, token: nil, locale: nil)
        clearDelivered()
        UIApplication.shared.unregisterForRemoteNotifications()
        if let previousCleanup = cleanupTask {
            previousCleanup.cancel()
        }
        cleanupTask = Task {
            await running?.value
            guard !Task.isCancelled, account == nil, mayExist,
                  let id = try? installation.read() else { return }
            do {
                try await api.delete("/mobile/push-devices/\(id)", token: token, timeout: 4)
                // A new owner might be scheduled while the cleanup is in
                // flight. That owner's subsequent upsert still wins.
                if account == nil { mayExist = false }
            } catch {}
        }
    }

    func receive(_ route: AlphaPushRoute) {
        let now = Date()
        if let lastRoute, lastRoute.route == route, now.timeIntervalSince(lastRoute.instant) < 2 {
            return
        }
        if let account, suspendedToken == account.token { return }
        lastRoute = (route, now)
        pendingRoute = PendingRoute(route: route, ownerID: account?.userID)
        routeRevision += 1
    }

    func pendingDestination(userID: String, token: String) -> AlphaPushRoute? {
        guard account?.userID == userID, account?.token == token, suspendedToken != token,
              let pendingRoute, pendingRoute.ownerID == nil || pendingRoute.ownerID == userID else { return nil }
        return pendingRoute.route
    }

    // A suspended task from a previous foreground transition must not consume
    // a newer notification or present anything after sign-out.
    func takeRoute(revision: Int, userID: String, token: String) -> AlphaPushRoute? {
        guard routeRevision == revision,
              let route = pendingDestination(userID: userID, token: token) else { return nil }
        pendingRoute = nil
        return route
    }

    func mayShowForeground(_ route: AlphaPushRoute) async -> Bool {
        guard let account, suspendedToken != account.token else { return false }
        guard case .notification = route else { return true }

        // APNs does not provide an account ID. Verify the event's ownership
        // before revealing a foreground banner, particularly on account switch.
        let api = self.api
        let allowed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                guard let item: Receipt = try? await api.get("/notifications/\(route.id)", token: account.token)
                else { return false }
                return item.id.lowercased() == route.id
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        return allowed && self.account == account && suspendedToken != account.token
    }

    private func enqueueSync() {
        syncRequested = true
        guard syncTask == nil else { return }
        syncTask = Task {
            await cleanupTask?.value
            while syncRequested {
                syncRequested = false
                await synchronize()
            }
            syncTask = nil
        }
    }

    private func synchronize() async {
        guard let account, suspendedToken != account.token,
              let environment, let permission else { return }
        // A pending first authorization is not a revocation of an old registration.
        if permission == .notDetermined { return }
        if permission == .denied {
            guard mayExist else { return }
            do {
                guard let id = try installation.read() else { throw AlphaPushError.keychain }
                try await api.delete("/mobile/push-devices/\(id)", token: account.token, timeout: 6)
                if self.account == account, self.permission?.acceptsPush != true { mayExist = false }
            } catch {
                // We retry on the next foreground or account refresh.
            }
            return
        }
        guard let apnsToken else { return }
        do {
            let device = Device(
                installationId: try installation.resolve(),
                apnsToken: apnsToken,
                apnsEnvironment: environment,
                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                locale: account.locale,
                timeZone: TimeZone.current.identifier,
                permissionStatus: permission
            )
            guard device != registeredDevice else { return }
            mayExist = true
            let receipt: Registration = try await api.send("/mobile/push-devices", token: account.token, body: device)
            guard receipt.active else { throw AlphaPushError.registrationRejected }
            if self.account == account, suspendedToken != account.token, self.permission == device.permissionStatus,
               self.apnsToken == apnsToken {
                registeredDevice = device
                status = .registered
            }
        } catch {
            if self.account == account, suspendedToken != account.token { status = .unavailable }
        }
    }

    private func clearDelivered() {
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        if #available(iOS 17, *) {
            center.setBadgeCount(0) { _ in }
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    private static func preferredLanguage(_ language: String?) -> String {
        switch language?.lowercased() {
        case "zh", "zh-cn", "zh-hans": return "zh-CN"
        case "zh-tw", "zh-hant", "zh-hk", "zh-mo": return "zh-TW"
        case "en", "en-us", "en-gb": return "en"
        default: return AlphaLanguage.serverCode
        }
    }
}

private struct AlphaPushInstallation {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(AlphaPush.bundleID).installation",
            kSecAttrAccount as String: AlphaUpdateCheck.installationAccount,
            kSecAttrSynchronizable as String: false,
        ]
    }

    func read() throws -> String? {
        var options = query
        options[kSecMatchLimit as String] = kSecMatchLimitOne
        options[kSecReturnData as String] = true
        var match: CFTypeRef?
        let result = SecItemCopyMatching(options as CFDictionary, &match)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let bytes = match as? Data,
              let identifier = String(data: bytes, encoding: .utf8),
              let id = UUID(uuidString: identifier) else { throw AlphaPushError.keychain }
        return id.uuidString.lowercased()
    }

    func resolve() throws -> String {
        if let id = try read() { return id }
        let id = UUID().uuidString.lowercased()
        var item = query
        item[kSecValueData as String] = Data(id.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return id
        case errSecDuplicateItem:
            guard let winner = try read() else { throw AlphaPushError.keychain }
            return winner
        default: throw AlphaPushError.keychain
        }
    }
}
