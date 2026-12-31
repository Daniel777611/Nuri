import Combine
import CryptoKit
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import AVFoundation
import SwiftUI
import UIKit
import UserNotifications

enum AlphaSettingsLanguage: String, CaseIterable {
    case system
    case simplified = "zh-CN"
    case traditional = "zh-TW"
    case english = "en"

    static let revisionKey = "nuri.swiftAlpha.settings.languageRevision"

    static func effective(userID: String, accountLanguage: String?) -> String {
        if let saved = UserDefaults.standard.string(forKey: key(userID)).flatMap(Self.init(rawValue:)) {
            return saved.languageCode
        }
        return accountLanguage.flatMap(Self.init(rawValue:))?.languageCode ?? AlphaLanguage.serverCode
    }

    static func mode(for userID: String) -> Self {
        UserDefaults.standard.string(forKey: key(userID)).flatMap(Self.init(rawValue:)) ?? .system
    }

    func save(for userID: String) {
        let defaults = UserDefaults.standard
        defaults.set(rawValue, forKey: Self.key(userID))
        defaults.set(defaults.integer(forKey: Self.revisionKey) &+ 1, forKey: Self.revisionKey)
    }

    var languageCode: String { self == .system ? AlphaLanguage.serverCode : rawValue }

    private static func key(_ userID: String) -> String { "nuri.swiftAlpha.settings.language.\(userID)" }
}

// Nuri has one voice across preview, calls, chat and narration. Older per-account
// preferences are intentionally ignored, even before Settings is first opened.
enum AlphaVoice: String, CaseIterable, Encodable, Sendable {
    case marin
    case annaSu = "anna_su"

    func label(locale: String) -> String {
        if self == .annaSu { return "Anna Su" }
        switch locale {
        case "zh-CN": return "女声 · 温柔"
        case "zh-TW": return "女聲 · 溫柔"
        default: return "Woman · Gentle"
        }
    }

    var deviceGender: AVSpeechSynthesisVoiceGender { .female }
}

@MainActor
struct AlphaSettings: View {
    let user: AlphaUser
    let token: String
    let aiAllowed: Bool
    let onConsentChanged: (Bool) -> Void
    let onUserUpdated: (AlphaUser) -> Void
    let onUnauthorized: () -> Void
    let onSignOut: () async throws -> Void
    let exitSettings: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var memories: [ProfileMemory]?
    @State private var selectedMemory: ProfileMemory?
    @State private var page: Page = .main
    @State private var profile: SettingsProfile?
    @State private var serverPrivacy: SettingsPrivacy?
    @State private var privacy: SettingsPrivacy?
    @State private var serverNotifications: SettingsNotifications?
    @State private var notifications: SettingsNotifications?
    fileprivate typealias Child = AlphaOnboarding.CloudChild
    @State private var children: [Child]?
    @State private var original: SettingsProfile?
    @State private var localGender: AlphaOnboarding.ParentGender?
    @State private var originalGender: AlphaOnboarding.ParentGender?
    @State private var childDraft = SettingsChildDraft()
    @State private var editing: Child?
    @State private var showMoreChild = false
    @State private var dialog: ProfileDialog?
    @State private var picker: PortraitSource?
    @State private var day = Date()
    @State private var showWheel = false
    @State private var reviewPending = false
    @State private var retryRead = false
    @State private var accountOrigin: Page = .main
    #if !NURI_PUBLIC
    @State private var community = CommunitySettingsState()
    #endif
    private enum ProfileDialog { case day, discard, remove, avatar, uncertain, clear }
    private enum PortraitSource: Int, Identifiable {
        case camera, library
        var id: Int { rawValue }
    }
    @State private var history: [SettingsNotice]?
    @State private var detail: SettingsNotice?
    @State private var showingPushShelf = false
    @State private var notificationStatus: UNAuthorizationStatus?
    @State private var loading = false
    @State private var saving = false
    @State private var showAdvancedNotifications = false
    @State private var showPrivacyInformation = false
    @State private var showSignOut = false
    @State private var showResetPassword = false
    #if NURI_PRO
    @State private var appleAvailable = false
    #endif
    @State private var showDeleteAccount = false
    @State private var status: String?
    @State private var failed = false
    @State private var choice: AlphaSettingsLanguage = .system
    @State private var previewing: AlphaVoice?
    @State private var previewTask: Task<Void, Never>?
    #if !NURI_PUBLIC
    @ObservedObject private var voiceAccess = AlphaVoiceAccess.shared
    @State private var checkingVoice = true
    @State private var voiceReady = false
    @State private var voiceRefresh = 0
    @State private var previewPlayer: AlphaVoiceClip?
    #endif
    @State private var previewRequest: UUID?

    private let api = AlphaAPI()

    private enum Page: Hashable {
        case main, personal, children, childEditor, family, notifications, systemNotifications
        #if !NURI_PUBLIC
        case communityPrefs, blockedParents
        #endif
        case history, notification, language, voice, privacy, consent, account, memories

        var previous: Self {
            switch self {
            case .systemNotifications, .history: return .notifications
            case .notification: return .history
            case .memories: return .account
            case .consent: return .privacy
            case .childEditor: return .children
            #if !NURI_PUBLIC
            case .blockedParents: return .communityPrefs
            #endif
            default: return .main
            }
        }
    }

    private var locale: String { AlphaSettingsLanguage.effective(userID: user.id, accountLanguage: user.language) }
    private var header: String {
        switch page {
        case .memories: return text("AI 记忆","AI 記憶","AI memories")
        case .main: return text("设置", "設定", "Settings")
        case .personal: return text("个人信息", "個人資訊", "Personal information")
        case .children: return text("孩子信息", "孩子資訊", "Children")
        case .childEditor: return text("孩子资料", "孩子資料", "Child profile")
        #if !NURI_PUBLIC
        case .communityPrefs: return text("社区偏好", "社區偏好", "Community preferences")
        case .blockedParents: return text("屏蔽的家长", "封鎖的家長", "Blocked parents")
        #endif
        case .family: return text("家庭偏好", "家庭偏好", "Family preferences")
        case .notifications: return text("通知设置", "通知設定", "Notification settings")
        case .systemNotifications: return text("设备通知权限", "裝置通知權限", "Device notification access")
        case .history: return text("通知记录", "通知紀錄", "Notification history")
        case .notification: return detail?.title ?? text("通知", "通知", "Notification")
        case .language: return text("语言", "語言", "Language")
        case .voice: return text("Nuri 声音", "Nuri 聲音", "Nuri voice")
        case .privacy, .consent: return text("隐私与 AI", "隱私與 AI", "Privacy & AI")
        case .account: return text("账号与安全", "帳號與安全", "Account & security")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    navigateBack()
                } label: {
                    Image("AlphaSettingsBack").renderingMode(.template).foregroundStyle(AlphaEntryStyle.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(saving)
                .accessibilityLabel(text("返回", "返回", "Back"))
                .accessibilityIdentifier("settings-back")
                Text(header).font(profileFont(20))
                    .foregroundStyle(AlphaEntryStyle.secondary)
                    .padding(.leading, 4)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .frame(height: 60)
            .padding(.leading, 12)
            .padding(.trailing, 24)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: page == .main ? 0 : 16) {
                    if loading {
                        HStack {
                            ProgressView()
                            Text(text("正在读取…", "正在讀取…", "Loading…")).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("alpha0-settings-loading")
                    }
                    if let status {
                        Text(status).font(.footnote).foregroundStyle(failed ? Color.red : .secondary)
                        if failed, page != .account && retryRead {
                            Button(text("重新读取", "重新讀取", "Reload")) { Task { await reload() } }
                                .disabled(saving || loading)
                        }
                    }
                    content
                        .disabled(saving || loading)
                }
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 40)
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .id(page)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let saveAction {
                    profileAction(saving ? text("保存中…","儲存中…","Saving…") : text("保存", "儲存", "Save"), action: saveAction)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 24)
                        .padding(.top, 10)
                        .padding(.bottom, 32)
                        .accessibilityIdentifier("settings-save")
                        .disabled(loading || saving)
                }
            }
        }
        .font(profileFont(16))
        .foregroundStyle(AlphaEntryStyle.ink)
        .background {
            GeometryReader { geometry in
                Image("AlphaSettingsBackdrop")
                    .resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .overlay(Color(red: 1, green: 0.98, blue: 0.95).opacity(0.78))
                    .blur(radius: 20, opaque: true)
                    .overlay(.white.opacity(0.5))
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .accessibilityHidden(dialog != nil)
        .disabled(dialog != nil)
        .blur(radius: dialog == nil ? 0 : 12)
        .overlay { if let dialog { profileDialog(dialog) } }
        .interactiveDismissDisabled(saving || hasChanges)
        .preferredColorScheme(.light)
        .fullScreenCover(item: $picker) { source in
            AlphaPortraitPicker(owner: user.id, token: token, camera: source == .camera, text: text) { success in
                picker = nil
                if !success { message(text("头像未保存，请重试。", "頭像未儲存，請重試。", "Photo not saved. Try again."), error: true) }
            }.id(user.id)
        }
        .alert(item:$selectedMemory) { item in
            Alert(title: Text(text("删除这条记忆？","刪除這條記憶？","Delete this memory?")),
                  message: Text(item.text),
                  primaryButton: .destructive(Text(text("删除","刪除","Delete"))) { forgetSelectedMemory(item) },
                  secondaryButton: .cancel(Text(text("取消","取消","Cancel"))))
        }
        .task(id: page) { await reload() }
        .onChange(of: phase) { value in
            if value != .active { stopVoicePreview() }
            if value == .active, page == .notifications || page == .systemNotifications {
                Task { await refreshDeviceNotifications() }
            }
        }
        .onChange(of: aiAllowed) { if !$0 { stopVoicePreview() } }
        .onChange(of: token) { _ in stopVoicePreview(); picker = nil; dialog = nil; exitSettings() }
        .onDisappear { stopVoicePreview() }
        .fullScreenCover(isPresented: $showingPushShelf) {
            AlphaPushShelf(userID: user.id, token: token, locale: locale, aiAllowed: aiAllowed, onUnauthorized: onUnauthorized)
        }
        .alert(text("退出登录？", "登出？", "Sign out?"), isPresented: $showSignOut) {
            Button(text("取消", "取消", "Cancel"), role: .cancel) {}
            Button(text("退出登录", "登出", "Sign out"), role: .destructive) {
                run {
                    try await onSignOut()
                    exitSettings()
                }
            }
        } message: {
            Text(text("随时重新登录，继续自己的对话。", "隨時重新登入，繼續自己的對話。", "Sign in again anytime to continue your conversations."))
        }
        .sheet(isPresented: $showDeleteAccount) {
            DeleteOwnAccount(user: user, token: token, text: text, onDeleted: onUnauthorized)
                .id(user.id)
        }
        .sheet(isPresented: $showResetPassword) {
            AlphaPasswordReset(email: user.email, chinese: locale.hasPrefix("zh"), returnToLogin: false) { _ in
                showResetPassword = false
                message(text("密码已更新。", "密碼已更新。", "Password updated."))
            }
        }
    }

    private var saveAction: (() -> Void)? {
        switch page {
        case .personal, .family:
            guard profile != nil else { return nil }
            return { saveProfile() }
        case .privacy:
            guard privacy != nil else { return nil }
            return { savePrivacy() }
        case .notifications:
            guard notifications != nil || privacy != nil else { return nil }
            return { saveNotifications() }
        default: return nil
        }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .main:
            link(text("个人信息", "個人資訊", "Personal information"), .personal)
            link(text("孩子信息", "孩子資訊", "Children"), .children)
            link(text("家庭偏好", "家庭偏好", "Family preferences"), .family)
            #if !NURI_PUBLIC
            link(text("社区偏好", "社區偏好", "Community preferences"), .communityPrefs)
            #endif
            row(text("我的收藏", "我的收藏", "Favorites")) { showingPushShelf = true }
            Divider().padding(.vertical, 16)
            link(text("通知设置", "通知設定", "Notification settings"), .notifications)
            link(text("语言", "語言", "Language"), .language)
            link(text("Nuri 声音", "Nuri 聲音", "Nuri voice"), .voice)
                .accessibilityIdentifier("alpha0-settings-voice")
            link(text("隐私与 AI", "隱私與 AI", "Privacy & AI"), .privacy)
            link(text("账号与安全", "帳號與安全", "Account & security"), .account)
#if !NURI_PUBLIC
            AlphaBuildInfo(linkLabel: text("在 TestFlight 中查看", "在 TestFlight 中查看", "View in TestFlight"))
#endif
        case .personal: if profile != nil { personalForm }
        case .memories: memoryRows
        case .children: childList
        case .childEditor: childEditor
        case .family: if profile != nil { familyForm }
        #if !NURI_PUBLIC
        case .communityPrefs, .blockedParents: communityRows
        #endif
        case .notifications:
            notificationRows
        case .systemNotifications:
            Text(text("允许通知后，Nuri 的提醒可以出现在这台设备上。", "允許通知後，Nuri 的提醒可以出現在這部裝置上。", "Allow notifications so Nuri’s reminders can appear on this device."))
            AlphaPill(text("允许通知", "允許通知", "Allow notifications")) {
                run {
                    let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
                    AlphaPush.shared.refreshPermission()
                    await refreshDeviceNotifications()
                    if allowed { show(.notifications) }
                    else { message(text("通知尚未允许。", "通知尚未允許。", "Notifications are not allowed yet."), error: true) }
                }
            }
            AlphaPill(text("暂不开启", "暫不開啟", "Not now"), secondary: true) { show(.notifications) }
        case .history:
            if let history {
                if history.isEmpty { note(text("暂无通知", "暫無通知", "No notifications yet")) }
                ForEach(history) { item in
                    row(item.title, detail: item.body) {
                        detail = item
                        show(.notification)
                    }
                }
            }
        case .notification:
            if let detail {
                Text(detail.content ?? detail.body ?? "").textSelection(.enabled)
            }
        case .language:
            ForEach(AlphaSettingsLanguage.allCases, id: \.self) { mode in
                choiceButton(languageLabel(mode), setting: mode, binding: Binding(
                    get: { choice }, set: { newValue in saveLanguage(newValue) }
                ))
                .disabled(saving)
            }
            note(text("页面与 Nuri 的内容会使用你选择的语言。", "頁面與 Nuri 的內容會使用你選擇的語言。", "Pages and Nuri content use your selected language when cloud sync is confirmed."))
        case .voice:
            #if NURI_PUBLIC
            voiceRow
            #else
            voiceControls
                .task(id: voiceRefresh) {
                    checkingVoice = true
                    defer { if !Task.isCancelled { checkingVoice = false } }
                    voiceReady = false
                    guard aiAllowed else { return }
                    do {
                        try await voiceAccess.refresh(token: token)
                        try Task.checkCancellation()
                        voiceReady = true
                        status = nil
                    } catch is CancellationError {
                    } catch AlphaAPIError.unauthorized {
                        if !Task.isCancelled { onUnauthorized() }
                    } catch {
                        if !Task.isCancelled {
                            message(text("暂时无法确认语音服务。", "暫時無法確認語音服務。",
                                         "Couldn’t verify the voice service."), error: true)
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in
                    if previewPlayer != nil { stopVoicePreview() }
                }
                .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceAudioInterrupted)) { _ in
                    stopVoicePreview()
                }
            #endif
            if !aiAllowed {
                note(text("允许 AI 后可试听。", "允許 AI 後可試聽。", "Allow AI to preview Nuri’s voice."))
            }
        case .privacy:
            privacyRows
        case .consent:
            consentRows
        case .account:
            Text(user.email).font(profileFont(16, medium: true)).textSelection(.enabled)
            row(text("重设密码", "重設密碼", "Reset password"),
                detail: text("通过此邮箱接收验证码", "透過此電子郵件接收驗證碼", "Send a verification code to this email")) {
                showResetPassword = true
            }
            #if NURI_PRO
            if user.appleLinked == true {
                note(text("已绑定 Apple", "已綁定 Apple", "Apple linked"))
            } else if appleAvailable {
                row(text("绑定 Apple", "綁定 Apple", "Link Apple")) { linkApple() }
            }
            #endif
            Divider()
            row(text("清除对话与 AI 记忆", "清除對話與 AI 記憶", "Clear chats and AI memories")) { dialog = .clear }
            Button(text("删除账号", "刪除帳號", "Delete account"), role: .destructive) {
                showDeleteAccount = true
            }
            .disabled(saving)
            .accessibilityIdentifier("delete-own-account")
            Divider()
            signOut
        }
    }

    #if NURI_PRO
    private func linkApple() {
        run {
            struct Linked: Decodable { let user: AlphaUser }
            do {
                let credential = try await AppleAccountAuthorization.shared.credential(for: .link, token: token)
                try AlphaSession.requireCurrentAccount(token: token)
                let linked: Linked = try await api.send("/auth/apple/link", token: token, body: credential)
                guard linked.user.id == user.id, linked.user.appleLinked == true else {
                    throw AlphaAPIError.invalidResponse
                }
                onUserUpdated(linked.user)
                saved()
            } catch AlphaAPIError.http(403, "APPLE_LINK_REAUTH_REQUIRED") {
                message(text("请重新登录后再绑定 Apple。", "請重新登入後再綁定 Apple。",
                             "Please sign in again before linking Apple."), error: true)
            } catch AlphaAPIError.http(409, "APPLE_IDENTITY_ALREADY_LINKED") {
                message(text("此 Apple 账号已绑定其他账号。", "此 Apple 帳號已綁定其他帳號。",
                             "This Apple ID is already linked to a different account."), error: true)
            }
        }
    }
    #endif

    #if !NURI_PUBLIC
    private var voiceControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if voiceReady, voiceAccess.selected != nil {
                voiceRow
            } else if aiAllowed && checkingVoice {
                ProgressView().frame(maxWidth: .infinity, minHeight: 52)
            } else if aiAllowed {
                Button(text("重新检查语音服务", "重新檢查語音服務", "Check voice service again")) {
                    voiceRefresh += 1
                }.foregroundStyle(Alpha0Style.plum)
            }
            // Revocation remains available offline or after a provider rollback.
            if voiceAccess.approved || (voiceReady && voiceAccess.selected == .annaSu) {
                toggle(text("同意使用 ElevenLabs 朗读", "同意使用 ElevenLabs 朗讀", "Allow ElevenLabs narration"),
                       detail: AlphaVoiceAccess.disclosure(locale),
                       value: Binding(get: { voiceAccess.approved }, set: { value in
                           voiceAccess.setApproval(value, token: token)
                       }), disabled: !voiceAccess.approved && !aiAllowed)
                    .accessibilityIdentifier("alpha-elevenlabs-consent")
            }
        }
    }
    #endif

    private var voiceRow: some View {
        #if NURI_PUBLIC
        let voice = AlphaVoice.marin
        #else
        let voice = voiceAccess.selected ?? .marin
        #endif
        let label = voice.label(locale: locale)
        return HStack(spacing: 8) {
            HStack {
                Text(label)
                Spacer()
                Image(systemName: "checkmark").foregroundStyle(Alpha0Style.plum)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isSelected)
            .accessibilityIdentifier("alpha0-voice-\(voice.rawValue)")
            Button { previewVoice(voice) } label: {
                if loadingPreview(voice) {
                    ProgressView().frame(width: 44, height: 44)
                } else {
                    Image(systemName: previewing == voice ? "stop.circle" : "play.circle")
                        .font(.system(size: 25)).frame(width: 44, height: 44)
                }
            }
            .accessibilityLabel(previewing == voice
                ? text("停止试听", "停止試聽", "Stop preview")
                : text("试听\(label)", "試聽\(label)", "Preview \(label)"))
            .accessibilityIdentifier("alpha0-voice-preview-\(voice.rawValue)")
            .disabled(!aiAllowed)
        }
        .buttonStyle(.plain)
    }

    private func loadingPreview(_ voice: AlphaVoice) -> Bool {
        #if NURI_PUBLIC
        return false
        #else
        return previewing == voice && previewPlayer == nil
        #endif
    }

    private func previewVoice(_ voice: AlphaVoice) {
        let togglingOff = previewing == voice
        stopVoicePreview()
        guard aiAllowed, !togglingOff else { return }
        status = nil
        let request = UUID()
        previewRequest = request
        previewing = voice
        previewTask = Task {
            defer { if previewRequest == request { stopVoicePreview() } }
            do {
                #if NURI_PUBLIC
                try Task.checkCancellation()
                guard previewRequest == request, page == .voice else { return }
                let sample = text("你好，我是诺瑞。今天，我们一起看看孩子的新发现。",
                                  "你好，我是諾瑞。今天，我們一起看看孩子的新發現。",
                                  "Hi, I'm Nuri. Let's see what your child discovered today.")
                try await AlphaLocalSpeech.speak(sample, locale: locale, voice: voice)
                #else
                let grant = try await voiceAccess.authorize(token: token)
                guard previewRequest == request, page == .voice else { return }
                guard voice == grant.voice else { throw AlphaVoiceError.mismatch }
                let data = try await api.voicePreview(grant: grant, locale: locale, token: token)
                try grant.validate(token: token)
                try Task.checkCancellation()
                guard previewRequest == request, page == .voice else { return }
                let player = try AlphaVoiceClip(data: data)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                previewPlayer = player
                try await player.play()
                try grant.validate(token: token)
                #endif
            } catch is CancellationError {
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled, previewRequest == request { onUnauthorized() }
            } catch {
                if !Task.isCancelled, previewRequest == request {
                    if let reason = error as? AlphaVoiceError { message(reason.localizedDescription, error: true); return }
                    message(text("暂时无法试听，请再试一次。", "暫時無法試聽，請再試一次。", "Could not play this preview. Try again."), error: true)
                }
            }
        }
    }

    private func stopVoicePreview() {
        previewRequest = nil
        previewTask?.cancel()
        previewTask = nil
        #if !NURI_PUBLIC
        if let previewPlayer {
            previewPlayer.stop()
            self.previewPlayer = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        previewing = nil
    }

    @ViewBuilder private var notificationRows: some View {
        row(text("系统通知", "系統通知", "System notifications"), detail: systemStatus) {
            if notificationStatus == .notDetermined { show(.systemNotifications) }
            else if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url) { opened in
                    if !opened {
                        message(text("系统设置未能打开。", "系統設定未能開啟。", "Could not open system settings."), error: true)
                    }
                }
            }
        }
        Divider()
        toggle(text("Nuri 关怀", "Nuri 關懷", "Nuri care"), detail: text("适时的一句问候", "適時的一句問候", "A thoughtful check-in"),
               value: notificationBinding(\.care), disabled: notifications == nil)
        toggle(text("内容推荐", "內容推薦", "Content recommendations"), detail: text("适合你家的育儿内容", "適合你家的育兒內容", "Parenting content for your family"),
               value: privacyBinding(\.dailyPush), disabled: privacy == nil || !aiAllowed && privacy?.dailyPush != true)
        toggle(text("聊天通知", "聊天通知", "Chat notifications"), detail: text("Nuri 对话更新", "Nuri 對話更新", "Nuri conversation updates"),
               value: notificationBinding(\.chat), disabled: notifications == nil)
        row(text("更多通知设置", "更多通知設定", "More notification settings")) { showAdvancedNotifications.toggle() }
        if showAdvancedNotifications {
            link(text("通知记录", "通知紀錄", "Notification history"), .history)
            toggle(text("显示通知预览", "顯示通知預覽", "Show notification previews"),
                   value: notificationBinding(\.showPreview), disabled: notifications == nil)
            Text(text("安静时段", "安靜時段", "Quiet hours"))
            HStack {
                field(text("开始", "開始", "From"), value: notificationTime(\.quietStart))
                field(text("结束", "結束", "Until"), value: notificationTime(\.quietEnd))
            }
            .disabled(notifications == nil || saving)
            if let timeZone = notifications?.timeZone { note(timeZone) }
            Button(text("重新读取", "重新讀取", "Reload")) { Task { await reload() } }
                .disabled(saving)
        }
    }

    @ViewBuilder private var privacyRows: some View {
        profileSwitch(text("允许 AI 陪伴", "允許 AI 陪伴", "Allow AI support"),
                      detail: text("允许 Nuri 使用你提供的资料与对话生成回应", "允許 Nuri 使用你提供的資料與對話生成回應", "Use the information and conversations you share to respond."),
                      value: Binding(get: { aiAllowed }, set: { _ in show(.consent) }), disabled: saving)
        Divider()
        profileSwitch(text("使用过往对话", "使用過往對話", "Use conversation history"), detail: text("帮助 Nuri 记住你的偏好", "協助 Nuri 記住你的偏好", "Help Nuri remember your preferences"),
               value: Binding(get: { privacy?.history == true }, set: {
                   privacy?.history = $0
                   if !$0 { privacy?.research = false }
               }), disabled: privacy == nil || !aiAllowed && privacy?.history != true)
        profileSwitch(text("联网搜索", "連網搜尋", "Search public sources"), detail: text("需要时搜索公开资料，提供来源", "需要時搜尋公開資料並提供來源", "Search public information and provide sources when needed"),
               value: privacyBinding(\.research), disabled: privacy?.history != true || !aiAllowed && privacy?.research != true)
        note(text("关闭 AI 后将停止生成新的 AI 回应，已有记录不会自动删除。", "關閉 AI 後將停止產生新的 AI 回應，已有紀錄不會自動刪除。", "Turning off AI stops new AI responses. Existing records are not deleted automatically."))
        link(text("管理账号与数据", "管理帳號與資料", "Manage account and data"), .account)
        row(text("更多隐私说明", "更多隱私說明", "More privacy information")) { showPrivacyInformation.toggle() }
        if showPrivacyInformation {
            Link(text("隐私政策", "隱私政策", "Privacy policy"), destination: URL(string: "https://nurifam.com/privacy")!)
        }
    }

    @ViewBuilder private var consentRows: some View {
        Text(text("Nuri 使用 OpenAI 生成回复和个性化建议。", "Nuri 使用 OpenAI 產生回應和個人化建議。", "Nuri uses OpenAI to generate replies and personalized suggestions."))
        Text(text("允许后，你提供的对话及必要的家庭资料可能会发送给 OpenAI。你可以随时撤回。", "允許後，你提供的對話及必要的家庭資料可能會傳送給 OpenAI。你可以隨時撤回。", "Allowing AI may send your conversation and relevant family information to OpenAI. You can withdraw permission at any time."))
        Link(text("Nuri 隐私政策", "Nuri 隱私政策", "Nuri privacy policy"), destination: URL(string: "https://nurifam.com/privacy")!)
        Link(text("OpenAI API 数据处理声明", "OpenAI API 資料處理聲明", "OpenAI API data-processing statement"), destination: URL(string: "https://developers.openai.com/api/docs/guides/your-data")!)
        AlphaPill(text("允许使用 AI", "允許使用 AI", "Allow AI")) {
            onConsentChanged(true)
            show(.privacy)
        }
        AlphaPill(text("暂不允许", "暫不允許", "Do not allow"), secondary: true) {
            onConsentChanged(false)
            show(.privacy)
        }
    }

    private var signOut: some View {
        Button(text("退出登录", "登出", "Sign out")) { showSignOut = true }
            .buttonStyle(.plain)
            .foregroundStyle(Alpha0Style.plum)
            .frame(minHeight: 44)
            .disabled(saving)
            .accessibilityIdentifier("profile-logout-btn")
    }

    private var systemStatus: String {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral: return text("已允许", "已允許", "Allowed")
        case .denied: return text("未允许", "未允許", "Not allowed")
        case .notDetermined: return text("尚未询问", "尚未詢問", "Not requested")
        default: return text("未能读取", "未能讀取", "Unavailable")
        }
    }

    private func languageLabel(_ mode: AlphaSettingsLanguage) -> String {
        switch mode {
        case .system: return text("跟随系统", "跟隨系統", "Follow system")
        case .simplified: return "简体中文"
        case .traditional: return "繁體中文"
        case .english: return "English"
        }
    }

    private func link(_ title: String, _ target: Page) -> some View {
        row(title) { show(target) }
    }

    private func row(_ title: String, detail: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                    if let detail, !detail.isEmpty { note(detail).lineLimit(2) }
                }
                Spacer()
                Image("AlphaSettingsNext").renderingMode(.template)
                    .foregroundStyle(AlphaEntryStyle.secondary).padding(.trailing, 4).accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saving)
    }

    private func note(_ label: String) -> Text {
        Text(label).font(profileFont(12, medium: true)).foregroundColor(AlphaEntryStyle.secondary)
    }

    private func field(_ label: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            note(label)
            TextField("", text: value)
                .accessibilityLabel(label)
                .padding(.horizontal, 16)
                .frame(minHeight: 54)
                .background(Color(red: 1, green: 0.98, blue: 0.96).opacity(0.9), in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.black.opacity(0.08)) }
                .disabled(saving)
        }
    }

    private func toggle(_ label: String, detail: String, value: Binding<Bool>, disabled: Bool) -> some View {
        Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                if !detail.isEmpty { note(detail) }
            }
            .padding(.vertical, 10)
        }
        .frame(minHeight: 68)
        .tint(Alpha0Style.plum)
        .disabled(disabled || saving)
    }

    private func toggle(_ label: String, value: Binding<Bool>, disabled: Bool) -> some View {
        toggle(label, detail: "", value: value, disabled: disabled)
    }

    private func choiceButton<T: Equatable>(_ label: String, setting: T, binding: Binding<T>) -> some View {
        Button { binding.wrappedValue = setting } label: {
            HStack {
                Text(label)
                Spacer()
                if binding.wrappedValue == setting {
                    Image(systemName: "checkmark").foregroundStyle(Alpha0Style.plum)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saving)
        .accessibilityAddTraits(binding.wrappedValue == setting ? .isSelected : [])
    }

    private func profileBinding<T>(_ path: WritableKeyPath<SettingsProfile, T>, default fallback: T) -> Binding<T> {
        Binding(get: { profile?[keyPath: path] ?? fallback }, set: { profile?[keyPath: path] = $0 })
    }

    private func privacyBinding(_ path: WritableKeyPath<SettingsPrivacy, Bool>) -> Binding<Bool> {
        Binding(get: { privacy?[keyPath: path] ?? false }, set: { privacy?[keyPath: path] = $0 })
    }

    private func notificationBinding(_ path: WritableKeyPath<SettingsNotifications, Bool>) -> Binding<Bool> {
        Binding(get: { notifications?[keyPath: path] ?? false }, set: { notifications?[keyPath: path] = $0 })
    }

    private func notificationTime(_ path: WritableKeyPath<SettingsNotifications, String>) -> Binding<String> {
        Binding(get: { notifications?[keyPath: path] ?? "" }, set: { notifications?[keyPath: path] = $0 })
    }

    private func text(_ simplified: String, _ traditional: String, _ english: String) -> String {
        switch locale {
        case "zh-CN": return simplified
        case "zh-TW": return traditional
        default: return english
        }
    }

    private func show(_ next: Page) {
        if page == .voice { stopVoicePreview() }
        if next == .account && page != .memories { accountOrigin = page }
        if next == .memories { memories = nil }
        if next == .children { children = nil }
        if next == .personal || next == .family { profile = nil; original = nil }
        dialog = nil
        page = next
        status = nil
        retryRead = false
        failed = false
    }

    private func message(_ message: String, error: Bool = false) {
        status = message
        failed = error
    }

    private func refreshDeviceNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationStatus = settings.authorizationStatus
    }

    private func reload() async {
        guard !saving else { return }
        let requested = page
        status = nil
        retryRead = false
        loading = ![.main, .consent, .account, .voice, .childEditor].contains(page)
        defer { if page == requested { loading = false } }

        do {
            switch requested {
            #if NURI_PRO
            case .account:
                appleAvailable = false
                let enabled = await AppleAccountAuthorization.isEnabled()
                if page == requested, !Task.isCancelled { appleAvailable = enabled }
            #endif
            case .personal, .family:
                let result: SettingsProfile = try await api.get("/auth/me", token: token)
                guard page == requested, !Task.isCancelled else { return }
                guard result.id == user.id else { throw AlphaAPIError.invalidResponse }
                profile = result
                original = result
                if requested == .personal {
                    originalGender = try? AlphaOnboarding.localGender(owner:user.id)
                    localGender = originalGender
                }
            case .memories:
                let rows = try await memoryList()
                if page == requested, !Task.isCancelled { memories = rows }
            case .children:
                let rows = try await readOwnedChildren()
                guard page == requested, !Task.isCancelled else { return }
                children = rows
                reviewPending = try ProfilePending.needsReview(owner: user.id, rows: rows)
            #if !NURI_PUBLIC
            case .communityPrefs, .blockedParents: try await loadCommunityRows()
            #endif
            case .notifications:
                async let device: Void = refreshDeviceNotifications()
                async let remote: SettingsNotifications = api.get("/notifications/preferences", token: token)
                async let cloud: SettingsPrivacy = api.get("/privacy", token: token)
                do {
                    let result = try await remote
                    if page == requested, !Task.isCancelled { notifications = result; serverNotifications = result }
                } catch is CancellationError {
                    return
                } catch AlphaAPIError.unauthorized {
                    throw AlphaAPIError.unauthorized
                } catch {
                    if page == requested, !Task.isCancelled {
                        notifications = nil
                        serverNotifications = nil
                        message(error.localizedDescription, error: true)
                    }
                }
                do {
                    let result = try await cloud
                    if page == requested, !Task.isCancelled { privacy = result; serverPrivacy = result }
                } catch {
                    if page == requested, !Task.isCancelled { privacy = nil; serverPrivacy = nil }
                    throw error
                }
                await device
            case .systemNotifications:
                await refreshDeviceNotifications()
            case .history:
                let result: SettingsNoticeList = try await api.get("/notifications?limit=30", token: token)
                if page == requested, !Task.isCancelled { history = result.items }
            case .notification:
                guard let value = detail, let id = UUID(uuidString: value.id) else { throw AlphaAPIError.invalidResponse }
                let result: SettingsNotice = try await api.get("/notifications/\(id.uuidString.lowercased())", token: token)
                if page == requested, !Task.isCancelled, UUID(uuidString: result.id) == id { detail = result }
            case .privacy, .language:
                if requested == .language { choice = AlphaSettingsLanguage.mode(for: user.id) }
                let result: SettingsPrivacy = try await api.get("/privacy", token: token)
                if page == requested, !Task.isCancelled { privacy = result; serverPrivacy = result }
            default: break
            }
        } catch is CancellationError {
        } catch AlphaAPIError.unauthorized {
            if page == requested && !Task.isCancelled { onUnauthorized() }
        } catch {
            if page == requested && !Task.isCancelled {
                retryRead = true
                if requested == .privacy || requested == .language { privacy = nil; serverPrivacy = nil }
                message(error.localizedDescription, error: true)
            }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !saving else { return }
        saving = true
        status = nil
        retryRead = false
        Task {
            defer { saving = false }
            do { try await work() }
            catch is CancellationError {}
            catch AlphaAPIError.unauthorized { onUnauthorized() }
            catch { message(error.localizedDescription, error: true) }
        }
    }

    private func saved() { message(text("修改已保存。", "修改已儲存。", "Changes saved.")) }

    private func saveLocalGender() throws {
        guard page == .personal, let localGender, localGender != originalGender else { return }
        try AlphaSession.requireCurrentAccount(token:token)
        try AlphaOnboarding.changeLocalGender(localGender,owner:user.id)
        originalGender = localGender
    }

    private func saveProfile() {
        guard let profile, let original else { return }
        let editingFamily = page == .family
        run {
            var fields = SettingsProfilePatch()
            if editingFamily {
                if profile.concerns != original.concerns { fields.concerns = profile.concerns }
                if profile.hobbies != original.hobbies { fields.hobbies = profile.hobbies }
                if profile.helpPreference != original.helpPreference { fields.helpPreference = profile.helpPreference }
            } else {
                let name = profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                if name != user.nickname, name.unicodeScalars.count > 8,
                   name.range(of: "\\p{Han}", options: .regularExpression) != nil {
                    message(text("中文称呼最多 8 个字符。", "中文稱呼最多 8 個字元。", "A Chinese name may contain up to 8 characters."), error: true)
                    return
                }
                if name != original.nickname { fields.nickname = name }
                let city = profile.city.trimmingCharacters(in: .whitespacesAndNewlines)
                if city != original.city { fields.city = city }
                if !profile.role.isEmpty && profile.role != original.role { fields.role = profile.role }
            }
            let current: SettingsProfile = try await api.get("/auth/me", token: token)
            try AlphaSession.requireCurrentAccount(token:token)
            guard current.id == user.id else { throw AlphaAPIError.invalidResponse }
            guard fields.unchanged(from: original, in: current) || fields.matches(current) else {
                message(text("资料已在别处修改，请重新读取。", "資料已在別處修改，請重新讀取。", "Profile changed elsewhere. Reload before saving."), error: true)
                retryRead = true
                return
            }
            if fields.matches(current) {
                self.profile = current
                self.original = current
                try saveLocalGender()
                saved()
                return
            }
            let reply: SettingsProfile
            do {
                reply = try await api.send("/auth/me", method: "PUT", token: token, body: fields)
            } catch AlphaAPIError.http(405, _) {
                try AlphaSession.requireCurrentAccount(token:token)
                reply = try await api.send("/auth/me", method: "PATCH", token: token, body: fields)
            }
            guard reply.id == user.id, fields.matches(reply) else { throw AlphaAPIError.invalidResponse }
            let verified: VerifiedProfile = try await api.get("/auth/me", token: token)
            try AlphaSession.requireCurrentAccount(token:token)
            guard verified.account.id == user.id, fields.matches(verified.profile) else { throw AlphaAPIError.invalidResponse }
            self.profile = verified.profile
            self.original = verified.profile
            onUserUpdated(verified.account)
            try saveLocalGender()
            saved()
        }
    }

    private func savePrivacy() {
        guard let privacy, let original = serverPrivacy else { return }
        run {
            let remote: SettingsPrivacy = try await api.get("/privacy", token: token)
            var merged = remote
            if privacy.history != original.history { merged.history = privacy.history }
            if privacy.research != original.research { merged.research = privacy.research }
            if !merged.history { merged.research = false }
            try await writePrivacy(merged, original: remote)
            saved()
        }
    }

    private func saveLanguage(_ mode: AlphaSettingsLanguage) {
        guard !saving else { return }
        choice = mode
        mode.save(for: user.id)
        run {
            let remote: SettingsPrivacy
            do { remote = try await api.get("/privacy", token: token) }
            catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
            catch { showDeviceLanguageOnly(); return }
            var merged = remote
            merged.language = mode.languageCode
            do {
                try await writePrivacy(merged, original: remote)
                saved()
            } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
            catch { showDeviceLanguageOnly() }
        }
    }

    private func showDeviceLanguageOnly() {
        message(text("本机语言已更改，云端语言尚未同步。", "本機語言已更改，雲端語言尚未同步。", "Language changed on this device. The cloud language was not synced."))
    }

    private func writePrivacy(_ merged: SettingsPrivacy, original: SettingsPrivacy) async throws {
        guard merged != original else { return }
        // Alpha requires AI permission for a full settings write containing a
        // positive AI preference. To decline, never silently unset unrelated flags.
        guard aiAllowed || !(merged.history || merged.research || merged.dailyPush) else {
            throw SettingsPrivacyChangeError.permissionRequired
        }
        let reply: SettingsPrivacy = try await api.send("/privacy", method: "PUT", token: token, body: merged)
        guard reply == merged else { throw AlphaAPIError.invalidResponse }
        privacy = reply
        serverPrivacy = reply
    }

    private func saveNotifications() {
        let draft = notifications
        let original = serverNotifications
        let dailyChanged = privacy?.dailyPush != serverPrivacy?.dailyPush
        let daily = privacy?.dailyPush
        run {
            if let draft, let original, draft != original {
                let valid = [draft.quietStart, draft.quietEnd].allSatisfy {
                    $0.range(of: "^([01][0-9]|2[0-3]):[0-5][0-9]$", options: .regularExpression) != nil
                }
                guard valid else {
                    message(text("安静时段请使用 HH:MM（24 小时制）。", "安靜時段請使用 HH:MM（24 小時制）。", "Use HH:MM (24-hour time) for quiet hours."), error: true)
                    return
                }
                let patch = SettingsNotificationPatch(
                    chat: draft.chat != original.chat ? draft.chat : nil,
                    care: draft.care != original.care ? draft.care : nil,
                    quietStart: draft.quietStart != original.quietStart ? draft.quietStart : nil,
                    quietEnd: draft.quietEnd != original.quietEnd ? draft.quietEnd : nil,
                    showPreview: draft.showPreview != original.showPreview ? draft.showPreview : nil
                )
                let _: SettingsNotificationPatch = try await api.send("/notifications/preferences", method: "PATCH", token: token, body: patch)
                let verified: SettingsNotifications = try await api.get("/notifications/preferences", token: token)
                guard patch.matches(verified) else { throw AlphaAPIError.invalidResponse }
                notifications = verified
                serverNotifications = verified
            }
            if dailyChanged, let daily {
                let remote: SettingsPrivacy = try await api.get("/privacy", token: token)
                var merged = remote
                merged.dailyPush = daily
                try await writePrivacy(merged, original: remote)
            }
            saved()
        }
    }
}

private enum SettingsPrivacyChangeError: LocalizedError {
    case permissionRequired
    var errorDescription: String? {
        AlphaLanguage.text("此设置仍包含已开启的 AI 功能。请先查看 AI 使用许可。", "This setting includes an enabled AI feature. Review AI permission first.")
    }
}

private struct SettingsProfile: Decodable, Equatable {
    let id: String
    var nickname: String
    var city: String
    var role: String
    var concerns: [String]
    var hobbies: String
    var helpPreference: String

    enum CodingKeys: String, CodingKey {
        case id, nickname, city, hobbies
        case role = "parent_role"
        case concerns = "top_concerns"
        case helpPreference = "help_preference"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        nickname = try values.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        city = try values.decodeIfPresent(String.self, forKey: .city) ?? ""
        role = try values.decodeIfPresent(String.self, forKey: .role) ?? ""
        concerns = try values.decodeIfPresent([String].self, forKey: .concerns) ?? []
        hobbies = try values.decodeIfPresent(String.self, forKey: .hobbies) ?? ""
        helpPreference = try values.decodeIfPresent(String.self, forKey: .helpPreference) ?? ""
    }
}

private struct SettingsProfilePatch: Encodable {
    var nickname: String? = nil
    var city: String? = nil
    var role: String? = nil
    var concerns: [String]? = nil
    var hobbies: String? = nil
    var helpPreference: String? = nil

    enum CodingKeys: String, CodingKey {
        case nickname, city, hobbies
        case role = "parent_role"
        case concerns = "top_concerns"
        case helpPreference = "help_preference"
    }
}

private struct SettingsPrivacy: Codable, Equatable {
    var history: Bool
    var research: Bool
    var dailyPush: Bool
    // PUT replaces the full privacy record. Preserve the server's existing
    // preference without exposing or changing it in the settings UI.
    var legacySharingChoice: Bool
    var language: String

    enum CodingKeys: String, CodingKey {
        case language
        case history = "allow_history_training"
        case research = "allow_external_content_research"
        case dailyPush = "daily_push"
        case legacySharingChoice = "anonymous_community_share"
    }
}

private struct SettingsNotifications: Decodable, Equatable {
    var chat: Bool
    var care: Bool
    var quietStart: String
    var quietEnd: String
    var timeZone: String
    var showPreview: Bool

    enum CodingKeys: String, CodingKey {
        case chat = "chat_enabled"
        case care = "care_enabled"
        case quietStart = "quiet_hours_start"
        case quietEnd = "quiet_hours_end"
        case timeZone = "time_zone"
        case showPreview = "show_preview"
    }
}

private struct SettingsNotificationPatch: Codable {
    var chat: Bool?
    var care: Bool?
    var quietStart: String?
    var quietEnd: String?
    var showPreview: Bool?

    enum CodingKeys: String, CodingKey {
        case chat = "chat_enabled"
        case care = "care_enabled"
        case quietStart = "quiet_hours_start"
        case quietEnd = "quiet_hours_end"
        case showPreview = "show_preview"
    }

    func matches(_ settings: SettingsNotifications) -> Bool {
        (chat == nil || chat == settings.chat)
            && (care == nil || care == settings.care)
            && (quietStart == nil || quietStart == settings.quietStart)
            && (quietEnd == nil || quietEnd == settings.quietEnd)
            && (showPreview == nil || showPreview == settings.showPreview)
    }
}

private struct SettingsNotice: Decodable, Identifiable {
    let id: String
    let title: String
    let body: String?
    let content: String?
}

private struct SettingsNoticeList: Decodable {
    let items: [SettingsNotice]
}

private struct DeleteOwnAccount: View {
    let user: AlphaUser
    let token: String
    let text: (String, String, String) -> String
    let onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmation = ""
    @State private var password = ""
    @State private var task: Task<Void, Never>?
    @State private var error: String?

    private var validPassword: Bool { (1...72).contains(password.utf8.count) }
    private var title: String { text("删除账号", "刪除帳號", "Delete account") }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    Text(user.email)
                    Text(text("删除后账号和关联数据将无法恢复。请在下方输入 DELETE 确认。",
                              "刪除後帳號和關聯資料將無法復原。請在下方輸入 DELETE 確認。",
                              "Your account and associated data cannot be recovered. Type DELETE below to confirm."))
                    TextField("DELETE", text: $confirmation)
                        .textInputAutocapitalization(.characters).disableAutocorrection(true)
                }
                Section {
                    SecureField(text("当前密码", "目前密碼", "Current password"), text: $password)
                        .textContentType(.password)
                    Button(title, role: .destructive) { submit(usingApple: false) }
                        .disabled(confirmation != "DELETE" || !validPassword)
                } footer: {
                    Text(text("没有密码？请先在「账号与安全」中重设密码。",
                              "沒有密碼？請先在「帳號與安全」中重設密碼。",
                              "No password? Reset it in Account & security first."))
                }
                #if NURI_PRO
                if user.appleLinked == true {
                    Section {
                        Button(text("通过 Apple 验证并删除账号", "透過 Apple 驗證並刪除帳號",
                                    "Verify with Apple and delete account"), role: .destructive) {
                            submit(usingApple: true)
                        }
                        .disabled(confirmation != "DELETE")
                    }
                }
                #endif
                if task != nil { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(task != nil)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("取消", "取消", "Cancel")) { dismiss() }.disabled(task != nil)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel(); password = "" }
    }

    private struct Result: Decodable { let account_deleted: Bool }

    private func submit(usingApple: Bool) {
        guard task == nil, !user.id.isEmpty, !token.isEmpty, confirmation == "DELETE",
              usingApple || validPassword else { return }
        let proof = usingApple ? nil : password
        password = ""
        error = nil
        task = Task { @MainActor in
            defer { task = nil }
            do {
                let api = AlphaAPI()
                let owner: AlphaUser = try await api.get("/auth/me", token: token)
                guard owner.id == user.id, owner.email == user.email else { throw AlphaAPIError.invalidResponse }
                let result: Result
                if let proof {
                    struct PasswordRequest: Encodable { let confirmation: String; let password: String }
                    try AlphaSession.requireCurrentAccount(token: token)
                    result = try await api.send("/auth/account", method: "DELETE", token: token, timeout: 60,
                                                body: PasswordRequest(confirmation: confirmation, password: proof))
                } else {
                    #if NURI_PRO
                    guard owner.appleLinked == true else { throw AlphaAPIError.invalidRequest }
                    struct AppleRequest: Encodable { let confirmation: String; let apple: AppleAccountCredential }
                    let apple = try await AppleAccountAuthorization.shared.credential(for: .delete, token: token)
                    try AlphaSession.requireCurrentAccount(token: token)
                    result = try await api.send("/auth/account", method: "DELETE", token: token, timeout: 60,
                                                body: AppleRequest(confirmation: confirmation, apple: apple))
                    #else
                    throw AlphaAPIError.invalidRequest
                    #endif
                }
                guard result.account_deleted else { throw AlphaAPIError.invalidResponse }
                await AlphaPortraitFiles.shared.remove(owner: user.id)
                try? ProfilePending.clear(owner: user.id)
                // Parent expires only the captured session. Never log out a later user.
                onDeleted()
            } catch is CancellationError {
            } catch AlphaAPIError.unauthorized, AlphaAPIError.http(403, _) {
                self.error = text("无法验证身份，请检查密码或重新登录。", "無法驗證身分，請檢查密碼或重新登入。",
                                  "Verification failed. Check your password or sign in again.")
            } catch {
                self.error = text("未确认删除结果，请重新检查账号状态。", "未確認刪除結果，請重新檢查帳號狀態。",
                                  "Deletion was not confirmed. Please check your account status.")
            }
        }
    }
}

#if !NURI_PUBLIC
struct AlphaBuildInfo: View {
    let linkLabel: String

    var body: some View {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            VStack(spacing: 2) {
                Text("Nuri Alpha \(version) (\(build))")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("alpha-installed-version")
                Button {
                    Task { @MainActor in
                        if await UIApplication.shared.open(AlphaUpdateCheck.testFlightAppURL) { return }
                        _ = await UIApplication.shared.open(AlphaUpdateCheck.testFlightPageURL)
                    }
                } label: {
                    Label(linkLabel, systemImage: "arrow.up.right.square")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Alpha0Style.plum)
                .accessibilityIdentifier("alpha-view-testflight")
            }
            .font(.footnote)
            .padding(.top, 24)
            .frame(maxWidth: .infinity)
        }
    }
}
#endif

private struct VerifiedProfile: Decodable {
    let account: AlphaUser
    let profile: SettingsProfile
    init(from decoder: Decoder) throws {
        account = try AlphaUser(from: decoder)
        profile = try SettingsProfile(from: decoder)
    }
}

private extension SettingsProfilePatch {
    func matches(_ p: SettingsProfile) -> Bool {
        (nickname == nil || nickname == p.nickname) && (city == nil || city == p.city)
            && (role == nil || role == p.role) && (hobbies == nil || hobbies == p.hobbies)
            && (helpPreference == nil || helpPreference == p.helpPreference)
            && (concerns == nil || Set(concerns ?? []) == Set(p.concerns))
    }

    func unchanged(from previous: SettingsProfile, in p: SettingsProfile) -> Bool {
        (nickname == nil || previous.nickname == p.nickname) && (city == nil || previous.city == p.city)
            && (role == nil || previous.role == p.role) && (hobbies == nil || previous.hobbies == p.hobbies)
            && (helpPreference == nil || previous.helpPreference == p.helpPreference)
            && (concerns == nil || previous.concerns == p.concerns)
    }
}

private struct SettingsChildDraft: Equatable {
    var nickname = ""
    var date = ""
    var gender = AlphaOnboarding.ChildGender.other
    var expecting = false
    var allergies = ""
    var notes = ""
    init(_ row: AlphaOnboarding.CloudChild? = nil) {
        guard let row else { return }
        let p = row.payload
        nickname = p.nickname
        date = p.birthDate
        gender = p.gender
        expecting = AlphaOnboarding.parseDate(date).map { $0 > AlphaOnboarding.today } ?? false
        allergies = p.allergies.joined(separator: "、")
        notes = p.notes
    }

    func payload(previous: AlphaOnboarding.CloudChild?) -> AlphaOnboarding.ChildPayload? {
        let name = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let day = AlphaOnboarding.parseDate(date),
              AlphaOnboarding.dateRange(expecting: expecting).contains(day) else { return nil }
        let old = previous?.allergies ?? []
        let items = allergies == old.joined(separator: "、") ? old :
            allergies.components(separatedBy: CharacterSet(charactersIn: ",，、;；\n"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return .init(nickname: name, birthDate: date, gender: gender, allergies: items, notes: notes)
    }
}

// Persist only fingerprints. Never resubmit a creation just because its reply was lost.
private struct ProfilePending: Codable {
    let fingerprint: String
    let existing: Set<String>

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func location(_ owner: String) throws -> URL {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
        return dir.appendingPathComponent("alpha-child-create-" + digest(owner))
    }
    static func record(owner: String, value: AlphaOnboarding.ChildPayload, rows: [AlphaOnboarding.CloudChild]) throws {
        let marker = Self(fingerprint: try value.fingerprint(), existing: Set(rows.map { digest($0.id) }))
        var file = try location(owner)
        try JSONEncoder().encode(marker).write(to: file, options: [.withoutOverwriting, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }
    static func read(_ owner: String) throws -> Self? {
        let file = try location(owner)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
    static func clear(owner: String) throws {
        let file = try location(owner)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
    func match(_ rows: [AlphaOnboarding.CloudChild]) throws -> AlphaOnboarding.CloudChild? {
        let newer = rows.filter { !existing.contains(Self.digest($0.id)) }
        guard newer.count == 1, let row = newer.first, try row.payload.fingerprint() == fingerprint else { return nil }
        return row
    }
    static func needsReview(owner: String, rows: [AlphaOnboarding.CloudChild]) throws -> Bool {
        guard let mark = try read(owner) else { return false }
        guard try mark.match(rows) != nil else { return true }
        try clear(owner: owner)
        return false
    }
}



private extension AlphaSettings {
    func profileFont(_ size: CGFloat, medium: Bool = false) -> Font {
        AlphaWelcomeFont.font(size: size, medium: medium, simplified: locale == "zh-CN")
    }

    func profileAction(_ label: String, secondary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(profileFont(16))
                .foregroundStyle(secondary ? AlphaEntryStyle.ink : .white)
                .padding(.horizontal, 10).multilineTextAlignment(.center)
                .frame(maxWidth: 212, minHeight: 50)
                .background(secondary ? Color(red: 1,green: 0.98,blue: 0.96) : AlphaEntryStyle.coral, in: Capsule())
                .shadow(color: Color.black.opacity(0.08), radius: 7, y: 5)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    func profileSwitch(_ label: String, detail: String, value: Binding<Bool>, disabled: Bool) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(label).font(profileFont(16))
                    if !detail.isEmpty { note(detail) }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Toggle(label, isOn: value).labelsHidden()
                    .tint(Color(red: 193/255, green: 160/255, blue: 221/255))
                    .scaleEffect(0.64).frame(width: 44, height: 44).allowsHitTesting(false)
                    .accessibilityHidden(true)
            }.frame(minHeight: detail.isEmpty ? 48 : 68).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(value.wrappedValue ? text("开","開","On") : text("关","關","Off"))
        .disabled(disabled || saving)
    }

    func chips(_ options: [(String,String)], selected: @escaping (String) -> Bool, choose: @escaping (String) -> Void) -> some View {
        let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible())]
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(options, id: \.0) { key, name in
                let active = selected(key)
                Button { choose(key) } label: {
                    Text(name).font(profileFont(16))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(active ? Color.white : AlphaEntryStyle.ink)
                        .padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 44)
                        .background(active ? Color(red: 193/255, green: 160/255, blue: 221/255)
                                           : Color(red: 1, green: 248/255, blue: 242/255), in: Capsule())
                        .shadow(color: .black.opacity(0.23), radius: 2, y: 4)
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    func profileBox<Body: View>(_ title: String, @ViewBuilder body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            note(title).frame(minHeight: 16)
            body().accessibilityLabel(title).padding(.horizontal,16)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .background(AlphaEntryStyle.composer, in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(AlphaEntryStyle.outline.opacity(2/3)).allowsHitTesting(false) }
        }
    }

    func profileInput(_ title: String, _ prompt: String, _ value: Binding<String>) -> some View {
        profileBox(title) {
            TextField(title, text: value, prompt: Text(prompt).foregroundColor(AlphaEntryStyle.ink))
                .submitLabel(.done)
        }
    }

    var personalForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button { presentDialog(.avatar) } label: {
                AlphaProfilePortrait(user: user, name: profile?.nickname ?? "", size: 56)
            }.buttonStyle(.plain).accessibilityLabel(text("更换头像", "更換頭像", "Change photo"))
            profileInput(text("称呼","稱呼","Name"), "", profileBinding(\.nickname, default:""))
                .accessibilityIdentifier("profile-name")
            profileInput(text("居住城市","居住城市","City"),text("稍后填写","稍後填寫","Add later"),profileBinding(\.city,default:""))
            VStack(alignment: .leading, spacing: 12) {
                Text(text("照护角色", "照護角色", "Caregiving role")).font(profileFont(18,medium:true))
                chips([("mom",text("妈妈","媽媽","Mom")), ("dad",text("爸爸","爸爸","Dad")),
                       ("other",text("照护者","照護者","Caregiver")), ("grandparent",text("祖辈","祖輩","Grandparent"))],
                      selected: { profile?.role == $0 }, choose: { profile?.role = $0 })
            }
            if localGender != nil {
                DisclosureGroup(text("性别（仅本机）","性別（僅本機）","Gender (on this device only)")) {
                    chips([("female", text("女","女","Female")), ("male", text("男","男","Male")),
                           ("hidden", text("隐藏","隱藏","Hidden"))],
                          selected: { localGender?.rawValue == $0 },
                          choose: { localGender = AlphaOnboarding.ParentGender(rawValue:$0) })
                    .padding(.top,8)
                }.tint(Alpha0Style.plum)
            }
        }
    }

    var familyForm: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(text("最近想关注什么？","最近想關注什麼？","What would you like to focus on?"))
                .font(profileFont(16,medium:true))
            chips([("sleep",text("睡眠","睡眠","Sleep")), ("emotion",text("情绪","情緒","Emotions")),
                   ("food",text("饮食","飲食","Food")), ("parenting",text("亲子沟通","親子溝通","Communication"))],
                  selected: { profile?.concerns.contains($0) == true }) { item in
                if profile?.concerns.contains(item) == true { profile?.concerns.removeAll { $0 == item } }
                else { profile?.concerns.append(item) }
            }
            profileInput(text("家庭习惯","家庭習慣","Family routines"), text("例如睡前一起读书","例如睡前一起讀書","For example, reading at bedtime"), profileBinding(\.hobbies,default:""))
            Text(text("你更需要怎样的支持？","你更需要怎樣的支持？","What kind of support helps you?"))
                .font(profileFont(18,medium:true))
            chips([("empathy",text("先被理解","先被理解","Being understood")),
                   ("solution",text("一起想办法","一起想辦法","Finding solutions")),
                   ("both",text("两者都需要","兩者都需要","Both"))],
                  selected: { profile?.helpPreference == $0 }, choose: { profile?.helpPreference = $0 })
        }
    }

    @ViewBuilder var childList: some View {
        if let children {
            VStack(spacing: 16) {
                if children.isEmpty {
                    VStack(alignment:.leading,spacing:4) {
                        Text(text("还没有添加孩子","還沒有新增孩子","No children added yet"))
                        note(text("添加后，Nuri 能提供更贴合孩子成长阶段的陪伴。","新增後，Nuri 能提供更貼合孩子成長階段的陪伴。","Add a profile for support tailored to your child’s stage."))
                    }.frame(maxWidth:.infinity, minHeight:72, alignment:.leading)
                }
                ForEach(children) { child in
                    row(child.nickname ?? text("孩子","孩子","Child"), detail: childSummary(child)) {
                        openEditor(child)
                    }.frame(minHeight:72).accessibilityIdentifier("child-row-\(child.id)")
                }
                if reviewPending {
                    note(text("上次添加的结果还未确认，请先核对列表。","上次新增的結果還未確認，請先核對清單。","Review the list before adding another child."))
                }
                profileAction(text("添加孩子","新增孩子","Add child")) {
                    if reviewPending { presentDialog(.uncertain) } else { openEditor(nil) }
                }.accessibilityIdentifier("child-add")
            }.frame(maxWidth:.infinity)
        }
    }

    func childSummary(_ row: Child) -> String {
        guard let value = row.birthDate, let date = AlphaOnboarding.parseDate(value) else {
            return text("孩子资料","孩子資料","Child profile")
        }
        if date > AlphaOnboarding.today { return text("预产期 ","預產期 ","Due ") + value }
        let months = AlphaOnboarding.calendar.dateComponents([.month], from: date, to: AlphaOnboarding.today).month ?? 0
        let age = months < 36 ? text("\(months) 个月","\(months) 個月","\(months) mo")
            : text("\(months / 12) 岁","\(months / 12) 歲","\(months / 12) yr")
        return value + " · " + age
    }

    var dayTitle: String {
        childDraft.expecting ? text("预产期","預產期","Due date") : text("出生日期","出生日期","Date of birth")
    }

    var childEditor: some View {
        VStack(alignment: .leading, spacing: 16) {
            profileInput(text("昵称","暱稱","Nickname"), "", $childDraft.nickname).accessibilityIdentifier("child-nickname")
            Button {
                day = AlphaOnboarding.parseDate(childDraft.date) ?? AlphaOnboarding.defaultDate(expecting: childDraft.expecting)
                showWheel = false
                presentDialog(.day)
            } label: {
                profileBox(dayTitle) {
                    Text(childDraft.date.isEmpty ? text("选择日期","選擇日期","Choose date") : childDraft.date)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("child-open-date-dialog")
            profileInput(text("过敏信息","過敏資訊","Allergies"), text("没有可留空","沒有可留空","Leave blank if none"), $childDraft.allergies)
                .accessibilityIdentifier("child-allergies")
            profileBox(text("想让 Nuri 了解的事","想讓 Nuri 了解的事","What Nuri should know")) {
                if #available(iOS 16, *) {
                    TextField("", text: $childDraft.notes, prompt: Text(text("选填","選填","Optional")).foregroundColor(AlphaEntryStyle.ink), axis:.vertical)
                        .lineLimit(1...6).padding(.vertical, 10)
                } else { TextField(text("选填","選填","Optional"), text: $childDraft.notes) }
            }.accessibilityIdentifier("child-notes")
            HStack {
                if editing != nil {
                    Button(text("移除孩子资料", "移除孩子資料", "Remove child profile")) { presentDialog(.remove) }
                        .foregroundStyle(Color(red: 0.66,green:0.30,blue:0.34))
                        .accessibilityIdentifier("child-delete-btn")
                }
                Spacer()
                Button(text("更多资料", "更多資料", "More details")) { showMoreChild.toggle() }
                    .foregroundStyle(Alpha0Style.plum).accessibilityIdentifier("child-more")
            }.buttonStyle(.plain).frame(minHeight: 44).padding(.top, 16)
            if showMoreChild {
                note(text("宝宝出生了吗？","寶寶出生了嗎？","Has your child been born?"))
                chips([("born",text("已出生","已出生","Born")),("due",text("尚未出生","尚未出生","Expecting"))],
                      selected: { ($0 == "due") == childDraft.expecting }) { value in
                    if childDraft.expecting != (value == "due") {
                        childDraft.expecting = value == "due"
                        childDraft.date = ""
                    }
                }
                note(text("性别（可选）","性別（選填）","Gender (optional)"))
                chips([("boy",text("男孩","男孩","Boy")),("girl",text("女孩","女孩","Girl")),
                       ("other",text("不选择","不選擇","Unspecified"))],
                      selected: { childDraft.gender.rawValue == $0 }) { childDraft.gender = .init(rawValue:$0) ?? .other }
            }
            profileAction(saving ? text("保存中…","儲存中…","Saving…") : text("保存", "儲存", "Save")) {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                persistChild()
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .accessibilityIdentifier("child-save-btn")
        }
    }


    private func presentDialog(_ item: ProfileDialog) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        dialog = item
    }

    func acceptDay() {
        guard AlphaOnboarding.dateRange(expecting: childDraft.expecting).contains(day) else { return }
        childDraft.date = AlphaOnboarding.formatDate(day)
        dialog = nil
    }

    var dialogDate: String {
        let formatter = DateFormatter()
        formatter.calendar = AlphaOnboarding.calendar
        formatter.timeZone = AlphaOnboarding.calendar.timeZone
        formatter.locale = Locale(identifier: locale)
        formatter.setLocalizedDateFormatFromTemplate("yMMMMd")
        return formatter.string(from: day)
    }

    func dialogActions(_ label: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            profileAction(text("取消", "取消", "Cancel"), secondary:true) { dialog = nil }
            profileAction(label) {
                dialog = nil
                perform()
            }
        }
    }

    private func profileDialog(_ item: ProfileDialog) -> some View {
        ZStack {
            Color.black.opacity(0.06).ignoresSafeArea().onTapGesture { dialog = nil }
            ViewThatFitsProfile {
                VStack(alignment: .leading, spacing: 20) {
                    switch item {
                    case .day:
                        Text(dayTitle).font(profileFont(20,medium:true))
                        Button { showWheel.toggle() } label: {
                            HStack {
                                VStack(alignment:.leading,spacing: 4) {
                                    Text(dialogDate).font(profileFont(16))
                                    note(text("年 / 月 / 日","年 / 月 / 日","Year / Month / Day"))
                                }
                                Spacer()
                                Image("AlphaSettingsNext").resizable().frame(width:20,height:20)
                            }.padding(16).background(AlphaEntryStyle.composer,in: RoundedRectangle(cornerRadius:18))
                        }.buttonStyle(.plain)
                        if showWheel {
                            DatePicker(dayTitle, selection: $day,
                                       in: AlphaOnboarding.dateRange(expecting:childDraft.expecting),
                                       displayedComponents:.date)
                                .datePickerStyle(.wheel).labelsHidden()
                                .environment(\.locale, Locale(identifier: locale))
                                .environment(\.calendar, AlphaOnboarding.calendar)
                                .environment(\.timeZone, AlphaOnboarding.calendar.timeZone)
                        }
                        dialogActions(text("确认","確認","Confirm")) { acceptDay() }
                    case .avatar:
                        portraitOptions
                    case .discard:
                        Text(text("放弃未保存的修改？","放棄未儲存的修改？","Discard unsaved changes?")).font(profileFont(20,medium:true))
                        Text(text("已保存的资料不会改变。","已儲存的資料不會改變。","Saved information will stay the same."))
                        dialogActions(text("放弃修改","放棄修改","Discard")) { show(page.previous) }
                    case .remove:
                        Text(text("移除孩子资料？","移除孩子資料？","Remove child profile?")).font(profileFont(20,medium:true))
                        Text(text("确认移除","確認移除","Remove ") + (editing?.nickname ?? "") + text("的资料？此操作无法撤销。","的資料？此操作無法復原。","? This cannot be undone."))
                        dialogActions(text("移除","移除","Remove")) { removeChild() }
                    case .uncertain:
                        Text(text("确认没有重复添加？","確認沒有重複新增？","Check for duplicate profiles")).font(profileFont(20,medium:true))
                        Text(text("上次保存未收到确认。请先核对列表，确认孩子尚未添加再继续。","上次儲存未收到確認。請先核對清單，確認孩子尚未新增再繼續。","The last save was not confirmed. Continue only if the child is missing from the list."))
                        dialogActions(text("已核对","已核對","Checked")) { reconcilePending() }
                    case .clear:
                        Text(text("清除对话与 AI 记忆","清除對話與 AI 記憶","Clear chats and AI memories")).font(profileFont(20,medium:true))
                        Text(text("暂不支持单独清除全部对话。你可以逐条管理 AI 记忆，保留家庭资料。","暫不支援單獨清除全部對話。你可以逐條管理 AI 記憶，保留家庭資料。","Clearing all chats separately is unavailable. Manage individual AI memories without removing family profiles."))
                        dialogActions(text("管理记忆","管理記憶","Manage")) { show(.memories) }
                    }
                }
                .font(profileFont(16)).foregroundStyle(AlphaEntryStyle.ink)
                .padding(24).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.white, in:RoundedRectangle(cornerRadius:28))
                .shadow(color:.black.opacity(0.08),radius:18,y:6)
                .padding(24).frame(maxWidth:500)
            }
        }.accessibilityAddTraits(.isModal)
    }

    func requestCamera() {
        dialog = nil
        Task {
            if UIImagePickerController.isSourceTypeAvailable(.camera),
               await AVCaptureDevice.requestAccess(for:.video), page == .personal {
                picker = .camera
            } else if page == .personal {
                message(text("相机不可用，请查看相机权限或从相册选择。","相機無法使用，請查看相機權限或從相簿選擇。","Check camera access or choose a photo from your library."),error:true)
            }
        }
    }
}

private struct ViewThatFitsProfile<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        GeometryReader { proxy in
            ScrollView(showsIndicators:false) {
                content().frame(maxWidth:.infinity, minHeight:proxy.size.height)
            }
        }
    }
}



private extension AlphaSettings {
    var hasChanges: Bool {
        switch page {
        case .childEditor: return childDraft != SettingsChildDraft(editing)
        case .personal: return profile != original || localGender != originalGender
        case .family: return profile != original
        case .privacy: return privacy != serverPrivacy
        default: return false
        }
    }

    func navigateBack() {
        guard !saving else { return }
        if dialog != nil { dialog = nil; return }
        if hasChanges { presentDialog(.discard); return }
        if page == .main { exitSettings(); return }
        show(page == .account ? accountOrigin : page.previous)
    }

    private func openEditor(_ row: Child?) {
        editing = row
        childDraft = SettingsChildDraft(row)
        showMoreChild = row == nil
        show(.childEditor)
    }

    func verifyActiveOwner() async throws {
        try AlphaSession.requireCurrentAccount(token:token)
        let account: AlphaUser = try await api.get("/auth/me", token:token)
        guard account.id == user.id else { throw AlphaAPIError.invalidResponse }
        try AlphaSession.requireCurrentAccount(token:token)
    }

    private func readOwnedChildren() async throws -> [Child] {
        try await verifyActiveOwner()
        let rows: [Child] = try await api.get("/children", token:token)
        try AlphaSession.requireCurrentAccount(token:token)
        return try Child.checked(rows,owner:user.id)
    }

    func childConflict() {
        message(text("资料已改变，请返回列表核对后再操作。","資料已改變，請返回清單核對後再操作。","The profile changed. Review the list before trying again."),error:true)
    }

    func reconcilePending() {
        run {
            let rows = try await readOwnedChildren()
            let changed = rows != children
            children = rows
            reviewPending = try ProfilePending.needsReview(owner:user.id, rows:rows)
            if !changed && reviewPending {
                try ProfilePending.clear(owner:user.id)
                reviewPending = false
                openEditor(nil)
            }
        }
    }

    func persistChild() {
        guard page == .childEditor,
              let value = childDraft.payload(previous: editing) else {
            message(text("请填写昵称，并选择有效的日期。","請填寫暱稱，並選擇有效的日期。","Enter a nickname and choose a valid date."),error:true)
            return
        }
        let before = editing
        run {
            let latest = try await readOwnedChildren()
            var persistedID: String?
            if let before {
                guard UUID(uuidString:before.id) != nil, let current = latest.first(where:{ $0.id == before.id }),
                      current.payload == before.payload || current.payload == value else { childConflict(); return }
                persistedID = before.id
                if current.payload != value {
                    let reply: Child = try await api.send("/children/\(before.id)", method:"PUT", token:token, body:value)
                    _ = try Child.checked([reply],owner:user.id)
                    guard reply.id == before.id, reply.payload == value else { throw AlphaAPIError.invalidResponse }
                }
            } else if let mark = try ProfilePending.read(user.id) {
                guard let recovered = try mark.match(latest), recovered.payload == value else {
                    message(text("尚未确认上次保存，请返回列表核对。","尚未確認上次儲存，請返回清單核對。","Review the list to confirm your last save."),error:true)
                    return
                }
                persistedID = recovered.id
            } else {
                guard Set(latest.map(\.id)) == Set((children ?? []).map(\.id)) else { childConflict(); return }
                try ProfilePending.record(owner:user.id,value:value,rows:latest)
                do {
                    let reply: Child = try await api.send("/children", token:token, body:value)
                    _ = try Child.checked([reply],owner:user.id)
                    guard reply.payload == value, !latest.contains(where:{ $0.id == reply.id }) else {
                        throw AlphaAPIError.invalidResponse
                    }
                    persistedID = reply.id
                } catch AlphaAPIError.unauthorized {
                    throw AlphaAPIError.unauthorized
                } catch let error as AlphaAPIError {
                    if case .http(let status, _) = error, [400,403,404,405,422].contains(status) {
                        try ProfilePending.clear(owner:user.id)
                        throw error
                    }
                    guard error.isTransient else { throw error }
                    // Ambiguous result: only a matching *new* server row is a receipt.
                }
            }
            let rows = try await readOwnedChildren()
            if before == nil {
                guard let recovered = try ProfilePending.read(user.id)?.match(rows),
                      persistedID == nil || recovered.id == persistedID, recovered.payload == value else {
                    throw AlphaAPIError.invalidResponse
                }
                try ProfilePending.clear(owner:user.id)
            } else {
                guard rows.first(where:{$0.id == persistedID})?.payload == value else { throw AlphaAPIError.invalidResponse }
            }
            show(.children)
            children = rows
        }
    }

    func removeChild() {
        guard page == .childEditor, let row = editing, UUID(uuidString:row.id) != nil else { return }
        run {
            let latest = try await readOwnedChildren()
            guard latest.first(where:{ $0.id == row.id })?.payload == row.payload else { childConflict(); return }
            try await api.delete("/children/\(row.id)", token:token)
            let rows = try await readOwnedChildren()
            guard !rows.contains(where:{ $0.id == row.id }) else { throw AlphaAPIError.invalidResponse }
            show(.children)
            children = rows
        }
    }
}

private struct ProfileMemory: Decodable, Identifiable, Equatable {
    let id: String
    let text: String
    let child_id: String?
    let editable_in: String?
    let source: String?
    let deletable: Bool?
    var isProfile: Bool {
        id.hasPrefix("profile:") || editable_in == "profile" || source == "onboarding"
    }
    var canRemove: Bool {
        !isProfile && deletable != false && UUID(uuidString:id) != nil
    }
}

private extension AlphaSettings {
    func memoryList() async throws -> [ProfileMemory] {
        try await verifyActiveOwner()
        let records: [ProfileMemory] = try await api.get("/memories",token:token)
        try AlphaSession.requireCurrentAccount(token:token)
        guard Set(records.map(\.id)).count == records.count else { throw AlphaAPIError.invalidResponse }
        return records
    }

    @ViewBuilder var memoryRows: some View {
        if let memories {
            if memories.isEmpty { note(text("暂无记忆","暫無記憶","No memories yet")) }
            ForEach(memories) { item in
                VStack(alignment:.leading,spacing:8) {
                    Text(item.text)
                    if item.isProfile {
                        Button(text("编辑资料","編輯資料","Edit profile")) {
                            show(item.child_id != nil || item.id.hasPrefix("profile:child:") ? .children : .personal)
                        }
                    } else if item.canRemove {
                        Button(text("删除这条记忆","刪除這條記憶","Delete this memory"), role:.destructive) {
                            selectedMemory = item
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                Divider()
            }
        }
    }

    func forgetSelectedMemory(_ item: ProfileMemory) {
        guard item.canRemove else { return }
        selectedMemory = nil
        run {
            let items = try await memoryList()
            guard items.contains(item) else { throw AlphaAPIError.invalidResponse }
            try await api.delete("/memories/\(item.id)",token:token)
            let result = try await memoryList()
            guard !result.contains(where:{ $0.id == item.id }) else { throw AlphaAPIError.invalidResponse }
            memories = result
        }
    }
}


// One normalized crop for both the circular preview and the saved JPEG.
// Translation is in viewport widths, so rotating the device keeps the crop.
private struct AlphaPortraitCrop {
    var zoom: CGFloat = 1
    var offset = CGSize.zero

    func adjusted(for size: CGSize, scale: CGFloat = 1, drag: CGSize = .zero) -> Self {
        let edge = min(size.width, size.height)
        guard edge > 0, edge.isFinite, zoom.isFinite, scale.isFinite else { return Self() }
        let magnification = min(4, max(1, zoom * scale))
        func axis(_ length: CGFloat, _ point: CGFloat) -> CGFloat {
            let limit = max(0, (length * magnification / edge - 1) / 2)
            return point.isFinite ? min(limit, max(-limit, point)) : 0
        }
        let x = axis(size.width, offset.width + drag.width)
        let y = axis(size.height, offset.height + drag.height)
        return Self(zoom: magnification, offset: CGSize(width: x, height: y))
    }

    func bounds(for size: CGSize, side: CGFloat) -> CGRect {
        let value = adjusted(for: size)
        let scale = side * value.zoom / max(0.0001, min(size.width, size.height))
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: (side - w) / 2 + value.offset.width * side,
                      y: (side - h) / 2 + value.offset.height * side, width: w, height: h)
    }
}

private enum AlphaPortraitState {
    case photo(UIImage), initials, external

    func canRemove(hasRemote: Bool) -> Bool {
        switch self {
        case .photo: return true
        case .initials: return false
        case .external: return hasRemote
        }
    }
}

// Personal photos are device-only. The original iOS client stored a JPEG data
// URL in Documents. Keep it readable until the user replaces that photo.
private actor AlphaPortraitFiles {
    static let shared = AlphaPortraitFiles()
    static let changed = Notification.Name("Nuri.Alpha.PersonalPhotoChanged")
    private let fm = FileManager.default

    private func local(_ owner: String, create: Bool) throws -> URL {
        guard !owner.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let root = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: create)
        var folder = root.appendingPathComponent("NuriPersonalPortraits", isDirectory: true)
        if create {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.protectionKey: FileProtectionType.complete])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        let key = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(key + ".jpg")
    }

    private func legacy(_ owner: String) -> URL? {
        guard owner.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
              let root = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let name = "nuri-personal-avatar-v1-\(owner).txt"
        let file = root.appendingPathComponent(name)
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .nameKey]),
              info.name == name, info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return file
    }

    func read(owner: String) -> UIImage? {
        if let file = try? local(owner, create: false),
           let jpeg = try? Data(contentsOf: file), let image = Self.decode(jpeg) { return image }
        let prefix = "data:image/jpeg;base64,"
        guard let file = legacy(owner),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 700_000,
              let raw = try? Data(contentsOf: file), raw.count < 700_000,
              let text = String(data: raw, encoding: .utf8), text.hasPrefix(prefix + "/9j/"),
              let jpeg = Data(base64Encoded: String(text.dropFirst(prefix.count))) else { return nil }
        return Self.decode(jpeg)
    }

    private static func decode(_ data: Data) -> UIImage? {
        guard data.count < 700_000, data.starts(with: [0xff, 0xd8, 0xff]),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source)
    }

    static func thumbnail(_ source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 768
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    func snapshot(owner: String) -> AlphaPortraitState {
        if let image = read(owner: owner) { return .photo(image) }
        guard let url = try? local(owner, create: false) else { return .initials }
        return fm.fileExists(atPath: url.appendingPathExtension("initials").path) ? .initials : .external
    }

    func save(_ image: UIImage, owner: String, crop: AlphaPortraitCrop = .init()) throws {
        try Task.checkCancellation()
        let size = image.size
        let edge = min(size.width, size.height)
        guard edge.isFinite, edge > 0, max(size.width, size.height).isFinite else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Draw pixels into a new square bitmap so metadata (including GPS)
        // cannot be inherited from the camera or photo library representation.
        let side = min(384, edge * image.scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let canvas = CGSize(width: side, height: side)
        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        let jpeg = renderer.jpegData(withCompressionQuality: 0.84) { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: canvas))
            image.draw(in: crop.bounds(for: size, side: side))
        }
        guard Self.decode(jpeg) != nil else { throw CocoaError(.fileReadCorruptFile) }
        let target = try local(owner, create: true)
        try Task.checkCancellation()
        try jpeg.write(to: target, options: [.atomic, .completeFileProtection])
        try? fm.removeItem(at: target.appendingPathExtension("initials"))
        if let prior = legacy(owner) { try? fm.removeItem(at: prior) }
    }

    // A device-only override also suppresses the sign-in image. Never mutate
    // the provider's profile. Roll back a new marker on deletion failure.
    func useInitials(owner: String) throws {
        try Task.checkCancellation()
        let target = try local(owner, create: true)
        let marker = target.appendingPathExtension("initials")
        let existed = fm.fileExists(atPath: marker.path)
        if !existed {
            try Data([1]).write(to: marker, options: [.atomic, .completeFileProtection])
        }
        do {
            if let prior = legacy(owner) { try fm.removeItem(at: prior) }
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        } catch {
            if !existed { try? fm.removeItem(at: marker) }
            throw error
        }
    }

    func remove(owner: String) {
        if let target = try? local(owner, create: false) {
            try? fm.removeItem(at: target)
            try? fm.removeItem(at: target.appendingPathExtension("initials"))
        }
        if let prior = legacy(owner) { try? fm.removeItem(at: prior) }
    }
}

struct AlphaProfilePortrait: View {
    let user: AlphaUser
    let name: String
    let size: CGFloat

    var body: some View {
        Portrait(user: user, name: name, size: size).id(user.id)
    }

    private struct Portrait: View {
        let user: AlphaUser
        let name: String
        let size: CGFloat
        @State private var portrait = AlphaPortraitState.initials
        @State private var revision = 0

        var body: some View {
            Group {
                if case .photo(let photo) = portrait {
                    Image(uiImage: photo).resizable().scaledToFill()
                } else if case .external = portrait, let url = user.profilePhotoURL {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() }
                        else { fallback }
                    }.id(url)
                } else {
                    fallback
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .task(id: revision) {
                let result = await AlphaPortraitFiles.shared.snapshot(owner: user.id)
                guard !Task.isCancelled else { return }
                portrait = result
            }
            .onReceive(NotificationCenter.default.publisher(for: AlphaPortraitFiles.changed)) { change in
                if change.object as? String == user.id { revision &+= 1 }
            }
        }

        private var fallback: some View {
            ZStack {
                Circle().fill(Color(red: 116 / 255, green: 92 / 255, blue: 131 / 255))
                if let initial = name.trimmingCharacters(in: .whitespacesAndNewlines).first {
                    Text(String(initial).uppercased()).font(.system(size: size >= 56 ? 24 : 18, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    Image(systemName: "person").foregroundStyle(.white)
                }
            }
        }
    }
}

private struct AlphaPortraitSourcePicker: UIViewControllerRepresentable {
    let owner: String
    let camera: Bool
    let onFinish: (Bool, UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController {
        if camera {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                let coordinator = context.coordinator
                DispatchQueue.main.async { coordinator.finish(false) }
                return UIViewController()
            }
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = [UTType.image.identifier]
            picker.delegate = context.coordinator
            return picker
        }
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        if context.coordinator.picker.owner != owner { context.coordinator.invalidate() }
    }

    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor final class Coordinator: NSObject, PHPickerViewControllerDelegate,
        UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let picker: AlphaPortraitSourcePicker
        private var finished = false
        private var progress: Progress?

        init(_ picker: AlphaPortraitSourcePicker) { self.picker = picker }

        func invalidate() {
            finished = true
            progress?.cancel()
        }

        func finish(_ ok: Bool, image: UIImage? = nil) {
            guard !finished else { return }
            finished = true
            picker.onFinish(ok, image)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(true) }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            select(info[.originalImage] as? UIImage)
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { finish(true); return }
            progress = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] url, _ in
                // The provider owns its temporary URL only for this callback.
                let image = url.flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
                    .flatMap { AlphaPortraitFiles.thumbnail($0) }
                DispatchQueue.main.async { [weak self] in self?.select(image) }
            }
        }

        private func select(_ image: UIImage?) {
            guard let image, min(image.size.width, image.size.height) > 0 else { finish(false); return }
            finish(true, image: image)
        }
    }
}

private extension AlphaSettings {
    var portraitOptions: some View {
        AlphaPortraitActions(owner: user.id, hasRemote: user.profilePhotoURL != nil, text: text,
                             camera: requestCamera, library: { dialog = nil; picker = .library },
                             remove: { dialog = nil; removePersonalPortrait() },
                             cancel: { dialog = nil })
    }

    func removePersonalPortrait() {
        guard page == .personal, !saving else { return }
        run {
            try AlphaSession.requireCurrentAccount(token: token)
            try await AlphaPortraitFiles.shared.useInitials(owner: user.id)
            try AlphaSession.requireCurrentAccount(token: token)
            NotificationCenter.default.post(name: AlphaPortraitFiles.changed, object: user.id)
        }
    }
}

private struct AlphaPortraitActions: View {
    let owner: String
    let hasRemote: Bool
    let text: (String, String, String) -> String
    let camera: () -> Void
    let library: () -> Void
    let remove: () -> Void
    let cancel: () -> Void
    @State private var mayRemove = false
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            option(text("拍照", "拍照", "Take photo"), action: camera)
            Divider()
            option(text("从相册选择", "從相簿選擇", "Choose from library"), action: library)
            if mayRemove {
                Divider()
                option(text("移除头像", "移除頭像", "Remove photo")) { confirming = true }
                    .foregroundStyle(Color(red: 0.66, green: 0.30, blue: 0.34))
                    .accessibilityIdentifier("profile-photo-remove")
            }
            Divider()
            option(text("取消", "取消", "Cancel"), action: cancel)
        }
        .task(id: owner) {
            let state = await AlphaPortraitFiles.shared.snapshot(owner: owner)
            if !Task.isCancelled { mayRemove = state.canRemove(hasRemote: hasRemote) }
        }
        .alert(text("移除头像？", "移除頭像？", "Remove photo?"), isPresented: $confirming) {
            Button(text("取消", "取消", "Cancel"), role: .cancel) {}
            Button(text("移除", "移除", "Remove"), role: .destructive, action: remove)
        } message: {
            Text(text("本机将恢复显示名字首字母。", "本機將恢復顯示名字首字母。",
                      "Your initials will appear on this device."))
        }
    }

    private func option(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity, minHeight: 54).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct AlphaPortraitPicker: View {
    let owner: String
    let token: String
    let camera: Bool
    let text: (String, String, String) -> String
    let onFinish: (Bool) -> Void
    @State private var candidate: UIImage?

    var body: some View {
        if let candidate {
            AlphaPortraitEditor(owner: owner, token: token, image: candidate, text: text,
                                onFinish: { onFinish(true) })
        } else {
            AlphaPortraitSourcePicker(owner: owner, camera: camera) { success, image in
                guard let image else { onFinish(success); return }
                candidate = image
            }
            .ignoresSafeArea()
        }
    }
}

private struct AlphaPortraitEditor: View {
    let owner: String
    let token: String
    let image: UIImage
    let text: (String, String, String) -> String
    let onFinish: () -> Void
    @State private var crop = AlphaPortraitCrop()
    @GestureState private var movement = CGSize.zero
    @GestureState private var magnification: CGFloat = 1
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        VStack(spacing: 18) {
            Text(text("调整头像", "調整頭像", "Adjust photo"))
                .font(.title3).padding(.top, 16)
            GeometryReader { geometry in
                let side = max(1, min(geometry.size.width, geometry.size.height, 360))
                let drag = CGSize(width: movement.width / side, height: movement.height / side)
                let live = crop.adjusted(for: image.size, scale: magnification, drag: drag)
                let frame = live.bounds(for: image.size, side: side)
                ZStack {
                    Color.white
                    Image(uiImage: image).resizable()
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
                .frame(width: side, height: side)
                .clipShape(Circle()).contentShape(Circle())
                .gesture(DragGesture(minimumDistance: 1)
                    .updating($movement) { value, drag, _ in drag = value.translation }
                    .onEnded { value in
                        let delta = CGSize(width: value.translation.width / side, height: value.translation.height / side)
                        crop = crop.adjusted(for: image.size, drag: delta)
                    })
                .simultaneousGesture(MagnificationGesture()
                    .updating($magnification) { value, zoom, _ in zoom = value }
                    .onEnded { zoom in crop = crop.adjusted(for: image.size, scale: zoom) })
                .accessibilityLabel(text("圆形头像预览", "圓形頭像預覽", "Circular photo preview"))
                .accessibilityIdentifier("profile-photo-preview")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Slider(value: Binding(get: { crop.zoom }, set: { value in
                crop = AlphaPortraitCrop(zoom: value, offset: crop.offset).adjusted(for: image.size)
            }), in: 1...4)
            .tint(Alpha0Style.plum)
            .accessibilityLabel(text("缩放", "縮放", "Zoom"))
            Text(text("拖动或缩放照片。头像仅保存在这台设备上，不会上传。",
                      "拖曳或縮放照片。頭像僅儲存在這部裝置上，不會上傳。",
                      "Drag or zoom to crop. Your photo stays on this device and won’t be uploaded."))
                .font(.footnote).foregroundStyle(AlphaEntryStyle.secondary).multilineTextAlignment(.center)
            if failed {
                Text(text("保存失败，原头像未更改。", "儲存失敗，原頭像未變更。",
                          "Couldn’t save. Your previous photo is unchanged."))
                    .font(.footnote).foregroundStyle(.red)
            }
            HStack(spacing: 12) {
                Button(action: onFinish) {
                    Text(text("取消", "取消", "Cancel"))
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(Color.white, in: Capsule())
                }
                Button {
                    failed = false
                    saving = true
                } label: {
                    Group {
                        if saving { ProgressView().tint(.white) }
                        else { Text(failed ? text("重试", "重試", "Retry") : text("确认", "確認", "Confirm")) }
                    }
                    .foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 50)
                    .background(AlphaEntryStyle.coral, in: Capsule())
                }
                .accessibilityIdentifier("profile-photo-confirm")
            }.buttonStyle(.plain).padding(.bottom, 16)
        }
        .disabled(saving)
        .foregroundStyle(AlphaEntryStyle.ink).padding(.horizontal, 24)
        .background(AlphaEntryStyle.composer.ignoresSafeArea())
        .interactiveDismissDisabled(saving)
        .task(id: saving) {
            guard saving else { return }
            do {
                try AlphaSession.requireCurrentAccount(token: token)
                try await AlphaPortraitFiles.shared.save(image, owner: owner, crop: crop)
                try AlphaSession.requireCurrentAccount(token: token)
                NotificationCenter.default.post(name: AlphaPortraitFiles.changed, object: owner)
                onFinish()
            } catch is CancellationError {
                if !Task.isCancelled { onFinish() }
            } catch {
                failed = true
                saving = false
            }
        }
    }
}


#if !NURI_PUBLIC
private struct CommunitySettingsState {
    struct Preferences: Decodable, Equatable {
        let version: Int
        let parent_message_notifications_enabled: Bool
        let profile_hidden: Bool
        let auto_translate_messages: Bool
    }
    struct ProfileStatus: Decodable {
        let exists: Bool
    }
    struct BlockedParent: Identifiable, Decodable {
        let id: String
        let name: String
        enum CodingKeys: String, CodingKey {
            case id = "parent_id", name = "display_name"
        }
    }
    struct BlockPage: Decodable {
        struct Item: Decodable { let parent: BlockedParent }
        let items: [Item]
        let has_more: Bool
        let next_cursor: String?
    }
    enum Change: String {
        case notifications = "parent_message_notifications_enabled"
        case visibility = "profile_hidden"
        case translation = "auto_translate_messages"

        func current(_ source: Preferences) -> Bool {
            switch self {
            case .notifications: return source.parent_message_notifications_enabled
            case .visibility: return source.profile_hidden
            case .translation: return source.auto_translate_messages
            }
        }
    }
    enum Confirmation {
        case unblock(BlockedParent)
        case makeVisible
    }
    struct Patch: Encodable {
        let change: Change
        let value: Bool
        let version: Int

        enum CodingKeys: String, CodingKey {
            case parent_message_notifications_enabled, profile_hidden, auto_translate_messages, expected_version
        }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(version, forKey: .expected_version)
            switch change {
            case .notifications: try values.encode(value, forKey: .parent_message_notifications_enabled)
            case .visibility: try values.encode(value, forKey: .profile_hidden)
            case .translation: try values.encode(value, forKey: .auto_translate_messages)
            }
        }
    }

    var owner: String?
    var preferences: Preferences?
    var hasProfile = false
    var showProfile = false
    var blocks: [BlockedParent]?
    var confirmation: Confirmation?
}

private extension AlphaSettings {
    @ViewBuilder var communityRows: some View {
        if community.owner == user.id, !loading {
            if page == .communityPrefs, let prefs = community.preferences {
                communityOptions(prefs)
                    .fullScreenCover(isPresented: $community.showProfile, onDismiss: {
                        if page == .communityPrefs { Task { await reload() } }
                    }) {
                        AlphaOwnCommunityProfile(token: token, language: locale, owner: user.id,
                                                 onUnauthorized: onUnauthorized)
                    }
                    .alert(text("重新显示我的资料？", "重新顯示我的資料？", "Show my profile again?"),
                           isPresented: communityConfirmation) {
                        Button(text("取消", "取消", "Cancel"), role: .cancel) {}
                        Button(text("重新显示", "重新顯示", "Show profile")) {
                            writeCommunityOption(.visibility, false)
                        }
                    } message: {
                        Text(text("其他家长将可以再次看到推荐中的你。", "其他家長將可以再次看到推薦中的你。",
                                  "Other parents may see you in recommendations again."))
                    }
            } else if page == .blockedParents, let parents = community.blocks {
                if parents.isEmpty {
                    noBlockedParents
                } else {
                    VStack(spacing: 0) {
                        ForEach(parents) { parent in
                            if parent.id != parents.first?.id {
                                AlphaEntryStyle.secondary.opacity(0.12).frame(height: 1)
                            }
                            blockedParentRow(parent)
                        }
                    }
                    .alert(text("解除屏蔽？", "解除封鎖？", "Unblock this parent?"),
                           isPresented: communityConfirmation, presenting: community.confirmation) { choice in
                        Button(text("取消", "取消", "Cancel"), role: .cancel) {}
                        Button(text("解除屏蔽", "解除封鎖", "Unblock")) {
                            if case .unblock(let parent) = choice { unblockParent(parent) }
                        }
                    } message: { _ in
                        Text(text("对方将可以再次与你联系；不会自动恢复好友关系。",
                                  "對方將可以再次與你聯繫，不會自動恢復好友關係。",
                                  "They can contact you again. Unblocking does not automatically restore the friendship."))
                    }
                }
            }
        }
    }

    var communityConfirmation: Binding<Bool> {
        Binding(get: { community.confirmation != nil }, set: { if !$0 { community.confirmation = nil } })
    }

    func communityOptions(_ prefs: CommunitySettingsState.Preferences) -> some View {
        let divider = AlphaEntryStyle.secondary.opacity(0.14).frame(height: 1)
        return VStack(alignment: .leading, spacing: 16) {
            row(text("交友资料与筛选", "交友資料與篩選", "Profile and matching"),
                detail: community.hasProfile ? text("已保存", "已儲存", "Saved") : text("未创建", "未建立", "Not set up")) {
                openCommunityProfile()
            }
            divider
            VStack(alignment: .leading, spacing: 12) {
                profileSwitch(text("家长消息通知", "家長訊息通知", "Messages from parents"), detail: "",
                              value: communityBinding(.notifications, prefs), disabled: saving)
                profileSwitch(text("隐藏我的资料", "隱藏我的資料", "Hide my profile"),
                              detail: text("暂停向其他家长推荐你；已有对话不受影响",
                                           "暫停向其他家長推薦你，已有對話不受影響",
                                           "Pause recommendations to other parents. Existing chats stay open."),
                              value: communityBinding(.visibility, prefs), disabled: saving)
                row(text("屏蔽的家长", "封鎖的家長", "Blocked parents")) { show(.blockedParents) }
            }
            divider
            profileSwitch(text("消息自动翻译", "訊息自動翻譯", "Auto-translate messages"), detail: "",
                          value: communityBinding(.translation, prefs), disabled: saving)
            Text(text("长按消息可查看原文", "長按訊息可查看原文", "Touch and hold a message to see the original."))
                .font(profileFont(12, medium: true)).foregroundStyle(AlphaEntryStyle.secondary)
        }
        .disabled(saving)
    }

    var noBlockedParents: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text("你可以随时重新选择", "你可以隨時重新選擇", "You can change your mind at any time"))
                .font(profileFont(16, medium: true)).frame(minHeight: 24)
            Text(text("解除屏蔽不会自动恢复好友关系。", "解除封鎖不會自動恢復好友關係。",
                      "Unblocking does not automatically restore a friendship."))
                .font(profileFont(16)).foregroundStyle(AlphaEntryStyle.secondary).frame(minHeight: 24)
            VStack(alignment: .leading, spacing: 12) {
                Text(text("目前没有屏蔽的家长", "目前沒有封鎖的家長", "No blocked parents"))
                    .font(profileFont(18, medium: true)).frame(minHeight: 26)
                Text(text("需要时，可在对话设置中屏蔽。", "需要時，可在對話設定中封鎖。", "You can block a parent in chat settings."))
                    .font(profileFont(16)).foregroundStyle(AlphaEntryStyle.secondary).frame(minHeight: 24)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func blockedParentRow(_ parent: CommunitySettingsState.BlockedParent) -> some View {
        let name = parent.name.isEmpty ? text("家长", "家長", "Parent") : parent.name
        return HStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                Image("AlphaCommunityFriendAvatarBackground").resizable().frame(width: 40, height: 40)
                Image("AlphaCommunityFriendAvatar").resizable().frame(width: 31.667, height: 27.667)
                    .offset(x: 4, y: 12.333)
            }
            .clipShape(Circle()).accessibilityHidden(true)
            Text(name).font(profileFont(16, medium: true))
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                community.confirmation = .unblock(parent)
            } label: {
                Text(text("取消屏蔽", "取消封鎖", "Unblock"))
                    .font(profileFont(14, medium: true))
                    .foregroundStyle(Color(red: 115 / 255, green: 92 / 255, blue: 132 / 255))
                    .frame(width: 96, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(text("取消屏蔽", "取消封鎖", "Unblock") + " " + name)
            .disabled(saving)
        }
        .padding(.vertical, 16)
    }

    func verifyCommunityAccount() async throws {
        try AlphaSession.requireCurrentAccount(token: token)
        let owner: AlphaUser = try await api.get("/auth/me", token: token)
        try AlphaSession.requireCurrentAccount(token: token)
        guard !user.id.isEmpty, owner.id == user.id else { throw AlphaAPIError.invalidResponse }
    }

    func loadCommunityRows() async throws {
        let target = page
        community = CommunitySettingsState()
        try await verifyCommunityAccount()
        var loaded = CommunitySettingsState()
        switch target {
        case .communityPrefs:
            let preferences: CommunitySettingsState.Preferences = try await api.get("/community/v1/preferences", token: token)
            guard preferences.version >= 0 else { throw AlphaAPIError.invalidResponse }
            let profile: CommunitySettingsState.ProfileStatus = try await api.get("/community/v1/profiles/me", token: token)
            loaded.preferences = preferences
            loaded.hasProfile = profile.exists
        case .blockedParents:
            loaded.blocks = try await fetchBlockedParents()
        default: return
        }
        try AlphaSession.requireCurrentAccount(token: token)
        guard page == target else { return }
        loaded.owner = user.id
        community = loaded
    }

    func openCommunityProfile() {
        guard community.owner == user.id, page == .communityPrefs, !saving else { return }
        run {
            try await verifyCommunityAccount()
            guard page == .communityPrefs else { return }
            community.showProfile = true
        }
    }

    func communityBinding(_ field: CommunitySettingsState.Change,
                          _ current: CommunitySettingsState.Preferences) -> Binding<Bool> {
        Binding(get: { field.current(community.preferences ?? current) }, set: { value in
            guard !saving, page == .communityPrefs, community.owner == user.id, let prefs = community.preferences,
                  field.current(prefs) != value else { return }
            if field == .visibility && !value {
                community.confirmation = .makeVisible
            } else {
                writeCommunityOption(field, value)
            }
        })
    }

    // Only change the requested field. Neither the AI consent nor the two-party
    // translation grant is modified by the display preference.
    func writeCommunityOption(_ field: CommunitySettingsState.Change, _ value: Bool) {
        guard !saving, page == .communityPrefs, community.owner == user.id, let prefs = community.preferences,
              field.current(prefs) != value else { return }
        if field == .translation && value && !aiAllowed {
            message(text("请先在隐私与 AI 中允许 AI 陪伴。", "請先在隱私與 AI 中允許 AI 陪伴。",
                         "First allow AI support in Privacy & AI."), error: true)
            return
        }
        run {
            try await verifyCommunityAccount()
            guard page == .communityPrefs, community.preferences == prefs else { return }
            let patch = CommunitySettingsState.Patch(change: field, value: value, version: prefs.version)
            let reply: CommunitySettingsState.Preferences
            do {
                reply = try await api.send("/community/v1/preferences", method: "PATCH", token: token, body: patch)
            } catch AlphaAPIError.http(409, _) {
                try await loadCommunityRows()
                message(text("设置已在其他设备上更新，请核对后重试。", "設定已在其他裝置上更新，請核對後重試。",
                             "Settings changed on another device. Check them and try again."), error: true)
                return
            }
            let verified: CommunitySettingsState.Preferences = try await api.get("/community/v1/preferences", token: token)
            try AlphaSession.requireCurrentAccount(token: token)
            guard page == .communityPrefs, reply.version > prefs.version, reply == verified,
                  field.current(verified) == value else { throw AlphaAPIError.invalidResponse }
            community.preferences = verified
        }
    }

    func fetchBlockedParents() async throws -> [CommunitySettingsState.BlockedParent] {
        var parents: [CommunitySettingsState.BlockedParent] = []
        var ids = Set<UUID>()
        var cursors = Set<String>()
        var path = "/community/v1/me/blocks"
        while true {
            try AlphaSession.requireCurrentAccount(token: token)
            let list: CommunitySettingsState.BlockPage = try await api.get(path, token: token)
            for item in list.items {
                guard let id = UUID(uuidString: item.parent.id), ids.insert(id).inserted else {
                    throw AlphaAPIError.invalidResponse
                }
                parents.append(item.parent)
            }
            if !list.has_more { return parents }
            guard let cursor = list.next_cursor, !cursor.isEmpty, cursors.insert(cursor).inserted,
                  var components = URLComponents(string: "/community/v1/me/blocks") else {
                throw AlphaAPIError.invalidResponse
            }
            components.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
            guard let next = components.string else { throw AlphaAPIError.invalidResponse }
            path = next
        }
    }

    func unblockParent(_ parent: CommunitySettingsState.BlockedParent) {
        guard !saving, page == .blockedParents, community.owner == user.id, UUID(uuidString: parent.id) != nil,
              community.blocks?.contains(where: { $0.id == parent.id }) == true else { return }
        run {
            try await verifyCommunityAccount()
            guard page == .blockedParents else { return }
            try await api.delete("/community/v1/me/blocks/\(parent.id)?confirmed=true", token: token)
            let remaining = try await fetchBlockedParents()
            try AlphaSession.requireCurrentAccount(token: token)
            guard page == .blockedParents, !remaining.contains(where: { $0.id == parent.id }) else {
                throw AlphaAPIError.invalidResponse
            }
            community.blocks = remaining
        }
    }
}
#endif
