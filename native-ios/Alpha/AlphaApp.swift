import SwiftUI
import UIKit
import UserNotifications

@main
struct AlphaApp: App {
    @UIApplicationDelegateAdaptor(AlphaAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var update: AlphaUpdate?
    @State private var updatePrompt = AlphaUpdatePromptState()

    var body: some Scene {
        WindowGroup {
            AlphaHome()
                .onOpenURL { _ = AlphaGoogleSignIn.handle($0) }
                .onAppear { updateScenePhase(scenePhase) }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { AlphaPush.shared.refreshPermission() }
                    updateScenePhase(phase)
                }
                .task(id: updatePrompt.opening) { [opening = updatePrompt.opening] in
                    await checkForUpdate(opening: opening)
                }
                .alert(updateTitle,
                       isPresented: Binding(get: { update != nil }, set: { if !$0 { update = nil } }),
                       presenting: update) { _ in
                    Button(updateCopy("现在更新", "立即更新", "Update Now")) {
                        Task { await openRelease() }
                    }
                    Button(updateCopy("稍后再说", "稍後再說", "Later"), role: .cancel) { }
                } message: { release in
                    Text(updateCopy("版本 \(release.displayVersion) 已在 \(storeName) 提供。",
                                    "版本 \(release.displayVersion) 已在 \(storeName) 提供。",
                                    "Version \(release.displayVersion) is available in \(storeName)."))
                }
        }
    }

    @MainActor
    private func updateScenePhase(_ phase: ScenePhase) {
        if phase == .background { updatePrompt.enteredBackground() }
        if phase == .active {
            updatePrompt.becameActive(alertIsVisible: update != nil)
            offerUpdateIfActive()
        }
    }

    @MainActor
    private func checkForUpdate(opening: Int) async {
        guard opening > 0, update == nil else { return }
        let candidate = await AlphaUpdateCheck.fetch()
        guard !Task.isCancelled else { return }
        updatePrompt.didCheck(candidate, opening: opening)
        offerUpdateIfActive()
    }

    @MainActor
    private func offerUpdateIfActive() {
        guard scenePhase == .active, update == nil, let candidate = updatePrompt.offerUpdate() else { return }
        update = candidate
    }

    private var updateTitle: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Nuri"
        return updateCopy("\(name) 有新版本", "\(name) 有新版本", "\(name) update available")
    }

    private var storeName: String {
        #if NURI_PRO
        return "App Store"
        #else
        return "TestFlight"
        #endif
    }

    @MainActor
    private func openRelease() async {
        #if NURI_PRO
        _ = await UIApplication.shared.open(AlphaUpdateCheck.appStoreURL)
        #else
        if await UIApplication.shared.open(AlphaUpdateCheck.testFlightAppURL) { return }
        _ = await UIApplication.shared.open(AlphaUpdateCheck.testFlightPageURL)
        #endif
    }

    private func updateCopy(_ simplified: String, _ traditional: String, _ english: String) -> String {
        switch AlphaLanguage.serverCode {
        case "zh-CN": return simplified
        case "zh-TW": return traditional
        default: return english
        }
    }
}

@MainActor
final class AlphaAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        AlphaPush.shared.didRegister(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AlphaPush.shared.didFailToRegister()
    }

    // Read UIKit's objects on the delegate callback. Only a value route crosses
    // to the main actor. A tap must not wait for a view, login or network I/O.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        guard let route = AlphaPushRoute.read(notification.request.content.userInfo) else {
            completionHandler([])
            return
        }
        Task { @MainActor in
            let allowed = await AlphaPush.shared.mayShowForeground(route)
            completionHandler(allowed ? [.banner, .list, .sound] : [])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        defer { completionHandler() }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = AlphaPushRoute.read(response.notification.request.content.userInfo) else { return }
        Task { @MainActor in AlphaPush.shared.receive(route) }
    }
}
