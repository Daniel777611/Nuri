import SwiftUI
import UIKit
import UserNotifications

@main
struct Alpha0App: App {
    @UIApplicationDelegateAdaptor(Alpha0AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var update: Alpha0Update?
    @State private var updatePrompt = Alpha0UpdatePromptState()

    var body: some Scene {
        WindowGroup {
            Alpha0Home()
                .onOpenURL { _ = AlphaGoogleSignIn.handle($0) }
                .onAppear { updateScenePhase(scenePhase) }
                .onChange(of: scenePhase) { phase in
                    if phase == .active { AlphaPush.shared.refreshPermission() }
                    updateScenePhase(phase)
                }
                .task(id: updatePrompt.opening) { [opening = updatePrompt.opening] in
                    await checkForUpdate(opening: opening)
                }
                .alert(updateCopy("Alpha0 有新版本", "Alpha0 有新版本", "Alpha0 update available"),
                       isPresented: Binding(get: { update != nil }, set: { if !$0 { update = nil } }),
                       presenting: update) { _ in
                    Button(updateCopy("现在更新", "立即更新", "Update Now")) {
                        Task { await openTestFlight() }
                    }
                    Button(updateCopy("稍后再说", "稍後再說", "Later"), role: .cancel) { }
                } message: { release in
                    Text(updateCopy("版本 \(release.displayVersion) 已在 TestFlight 提供。",
                                    "版本 \(release.displayVersion) 已在 TestFlight 提供。",
                                    "Version \(release.displayVersion) is available in TestFlight."))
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
        let candidate = await Alpha0UpdateCheck.fetch()
        guard !Task.isCancelled else { return }
        updatePrompt.didCheck(candidate, opening: opening)
        offerUpdateIfActive()
    }

    @MainActor
    private func offerUpdateIfActive() {
        guard scenePhase == .active, update == nil, let candidate = updatePrompt.offerUpdate() else { return }
        update = candidate
    }

    @MainActor
    private func openTestFlight() async {
        if await UIApplication.shared.open(Alpha0UpdateCheck.testFlightAppURL) { return }
        _ = await UIApplication.shared.open(Alpha0UpdateCheck.testFlightPageURL)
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
final class Alpha0AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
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

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        guard let route = AlphaPushRoute.read(notification.request.content.userInfo),
              await AlphaPush.shared.mayShowForeground(route) else { return [] }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = AlphaPushRoute.read(response.notification.request.content.userInfo) else { return }
        await AlphaPush.shared.receive(route)
    }
}
