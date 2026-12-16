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

enum AlphaVoice: String, CaseIterable, Encodable, Sendable {
    case marin, coral, cedar, echo

    static let revisionKey = "nuri.swiftAlpha.settings.voiceRevision"

    static func selected(for userID: String) -> Self {
        UserDefaults.standard.string(forKey: key(userID)).flatMap(Self.init(rawValue:)) ?? .marin
    }

    func save(for userID: String) {
        guard Self.selected(for: userID) != self else { return }
        let defaults = UserDefaults.standard
        defaults.set(rawValue, forKey: Self.key(userID))
        defaults.set(defaults.integer(forKey: Self.revisionKey) &+ 1, forKey: Self.revisionKey)
    }

    func label(locale: String) -> String {
        let copy: (simplified: String, traditional: String, english: String)
        switch self {
        case .marin: copy = ("女声 · 温柔", "女聲 · 溫柔", "Woman · Gentle")
        case .coral: copy = ("女声 · 清亮", "女聲 · 清亮", "Woman · Bright")
        case .cedar: copy = ("男声 · 温和", "男聲 · 溫和", "Man · Warm")
        case .echo: copy = ("男声 · 沉稳", "男聲 · 沉穩", "Man · Calm")
        }
        switch locale {
        case "zh-CN": return copy.simplified
        case "zh-TW": return copy.traditional
        default: return copy.english
        }
    }

    var deviceGender: AVSpeechSynthesisVoiceGender {
        self == .marin || self == .coral ? .female : .male
    }

    var prefersAlternateDeviceVoice: Bool { self == .coral || self == .echo }

    private static func key(_ userID: String) -> String { "nuri.swiftAlpha.settings.voice.\(userID)" }
}

private struct AlphaVoiceKey: EnvironmentKey {
    static let defaultValue = AlphaVoice.marin
}

extension EnvironmentValues {
    var alphaVoice: AlphaVoice {
        get { self[AlphaVoiceKey.self] }
        set { self[AlphaVoiceKey.self] = newValue }
    }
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
    @State private var page: Page = .main
    @State private var profile: SettingsProfile?
    @State private var serverPrivacy: SettingsPrivacy?
    @State private var privacy: SettingsPrivacy?
    @State private var serverNotifications: SettingsNotifications?
    @State private var notifications: SettingsNotifications?
    @State private var children: [SettingsChild]?
    @State private var history: [SettingsNotice]?
    @State private var detail: SettingsNotice?
    @State private var favorites: [SettingsFavorite]?
    @State private var favorite: SettingsFavorite?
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
    #if NURI_PUBLIC
    @State private var showDeleteAccount = false
    #endif
    @State private var status: String?
    @State private var failed = false
    @State private var choice: AlphaSettingsLanguage = .system
    @State private var voiceChoice: AlphaVoice = .marin
    @State private var previewing: AlphaVoice?
    @State private var previewTask: Task<Void, Never>?
    #if !NURI_PUBLIC
    @State private var previewPlayer: AVAudioPlayer?
    #endif
    @State private var previewRequest: UUID?

    private let api = AlphaAPI()

    private enum Page: Equatable {
        case main, personal, children, family, favorites, favorite, notifications, systemNotifications
        case history, notification, language, voice, privacy, consent, account

        var previous: Self {
            switch self {
            case .systemNotifications, .history: return .notifications
            case .notification: return .history
            case .favorite: return .favorites
            case .consent: return .privacy
            default: return .main
            }
        }
    }

    private var locale: String { AlphaSettingsLanguage.effective(userID: user.id, accountLanguage: user.language) }
    private var header: String {
        switch page {
        case .main: return text("设置", "設定", "Settings")
        case .personal: return text("个人信息", "個人資訊", "Personal information")
        case .children: return text("孩子信息", "孩子資訊", "Children")
        case .family: return text("家庭偏好", "家庭偏好", "Family preferences")
        case .favorites: return text("我的收藏", "我的收藏", "Favorites")
        case .favorite: return text("已保存的内容", "已儲存的內容", "Saved content")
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
                    if page == .main { exitSettings() } else { show(page.previous) }
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 17))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(saving)
                .accessibilityLabel(text("返回", "返回", "Back"))
                .accessibilityIdentifier("settings-back")
                Text(header).font(.system(size: 20))
                    .foregroundStyle(.secondary)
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
                        if failed, page != .account {
                            Button(text("重新读取", "重新讀取", "Reload")) { Task { await reload() } }
                                .disabled(saving || loading)
                        }
                    }
                    content
                }
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 40)
                .frame(maxWidth: 500)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let saveAction {
                    AlphaPill(text("保存", "儲存", "Save"), action: saveAction)
                        .frame(maxWidth: 212)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .disabled(loading || saving)
                }
            }
        }
        .foregroundStyle(Color(red: 0.29, green: 0.27, blue: 0.30))
        .background {
            GeometryReader { geometry in
                Image("AlphaSettingsBackdrop")
                    .resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .overlay(Color(red: 1, green: 0.98, blue: 0.95).opacity(0.78))
                    .overlay(.white.opacity(0.5))
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
        }
        .interactiveDismissDisabled(saving)
        .task(id: page) { await reload() }
        .onChange(of: phase) { value in
            if value != .active { stopVoicePreview() }
            if value == .active, page == .notifications || page == .systemNotifications {
                Task { await refreshDeviceNotifications() }
            }
        }
        .onChange(of: aiAllowed) { if !$0 { stopVoicePreview() } }
        .onChange(of: token) { _ in stopVoicePreview() }
        .onDisappear { stopVoicePreview() }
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
        #if NURI_PUBLIC
        .sheet(isPresented: $showDeleteAccount) {
            DeleteOwnAccount(user: user, token: token, text: text, onDeleted: onUnauthorized)
                .id(user.id)
        }
        #endif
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
            link(text("我的收藏", "我的收藏", "Favorites"), .favorites)
            Divider().padding(.vertical, 16)
            link(text("通知设置", "通知設定", "Notification settings"), .notifications)
            link(text("语言", "語言", "Language"), .language)
            link(text("Nuri 声音", "Nuri 聲音", "Nuri voice"), .voice)
                .accessibilityIdentifier("alpha0-settings-voice")
            link(text("隐私与 AI", "隱私與 AI", "Privacy & AI"), .privacy)
            link(text("账号与安全", "帳號與安全", "Account & security"), .account)
            signOut.padding(.top, 32)
        case .personal:
            if profile != nil {
                field(text("称呼", "稱呼", "Name"), value: profileBinding(\.nickname, default: ""))
                    .accessibilityIdentifier("profile-name")
                field(text("居住城市", "居住城市", "City"), value: profileBinding(\.city, default: ""))
                Text(text("照护角色", "照護角色", "Caregiving role"))
                choiceButton(text("妈妈", "媽媽", "Mom"), setting: "mom", binding: profileBinding(\.role, default: ""))
                choiceButton(text("爸爸", "爸爸", "Dad"), setting: "dad", binding: profileBinding(\.role, default: ""))
                choiceButton(text("照护者", "照護者", "Caregiver"), setting: "other", binding: profileBinding(\.role, default: ""))
            }
        case .children:
            if let children {
                if children.isEmpty { note(text("还没有添加孩子资料。", "尚未新增孩子資料。", "No child profiles added.")) }
                ForEach(children) { child in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(child.nickname)
                        if let birthDate = child.birthDate { note(birthDate) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .family:
            if profile != nil {
                Text(text("最近想关注什么？", "最近想關注什麼？", "What would you like to focus on?"))
                ForEach([("sleep", text("睡眠", "睡眠", "Sleep")), ("emotion", text("情绪", "情緒", "Emotions")),
                         ("food", text("饮食", "飲食", "Food")), ("parenting", text("亲子沟通", "親子溝通", "Communication"))], id: \.0) { option in
                    Toggle(option.1, isOn: Binding(
                        get: { profile?.concerns.contains(option.0) == true },
                        set: { enabled in
                            profile?.concerns.removeAll { $0 == option.0 }
                            if enabled { profile?.concerns.append(option.0) }
                        }
                    ))
                    .tint(Alpha0Style.plum)
                }
                field(text("家庭习惯", "家庭習慣", "Family routines"), value: profileBinding(\.hobbies, default: ""))
                Text(text("你更需要怎样的支持？", "你更需要怎樣的支持？", "What kind of support helps you?"))
                choiceButton(text("先被理解", "先被理解", "Being understood"), setting: "empathy", binding: profileBinding(\.helpPreference, default: ""))
                choiceButton(text("一起想办法", "一起想辦法", "Finding solutions"), setting: "solution", binding: profileBinding(\.helpPreference, default: ""))
                choiceButton(text("两者都需要", "兩者都需要", "Both"), setting: "both", binding: profileBinding(\.helpPreference, default: ""))
            }
        case .favorites:
            if let favorites {
                if favorites.isEmpty { note(text("这里还没有收藏。", "這裡還沒有收藏。", "No saved content yet.")) }
                ForEach(favorites) { item in
                    row(item.title, detail: item.typeLabel) {
                        favorite = item
                        show(.favorite)
                    }
                }
            }
        case .favorite:
            if let favorite {
                Text(favorite.title).font(.title3)
                Text(favorite.summary ?? favorite.body ?? "").textSelection(.enabled)
            }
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
            ForEach(AlphaVoice.allCases, id: \.self) { voice in
                voiceRow(voice)
            }
            if !aiAllowed {
                note(text("允许 AI 后可试听。", "允許 AI 後可試聽。", "Allow AI to preview a voice."))
            }
        case .privacy:
            privacyRows
        case .consent:
            consentRows
        case .account:
            Text(user.email).font(.headline).textSelection(.enabled)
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
            signOut
            #if NURI_PUBLIC
            Button(text("删除账号", "刪除帳號", "Delete account"), role: .destructive) {
                showDeleteAccount = true
            }
            .disabled(saving)
            .accessibilityIdentifier("delete-own-account")
            #endif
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

    private func voiceRow(_ voice: AlphaVoice) -> some View {
        let label = voice.label(locale: locale)
        return HStack(spacing: 8) {
            Button {
                if previewing != voice { stopVoicePreview() }
                voice.save(for: user.id)
                voiceChoice = voice
            } label: {
                HStack {
                    Text(label)
                    Spacer()
                    if voiceChoice == voice {
                        Image(systemName: "checkmark").foregroundStyle(Alpha0Style.plum)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(voiceChoice == voice ? .isSelected : [])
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
                let data = try await api.voicePreview(voice, locale: locale, token: token)
                try Task.checkCancellation()
                guard previewRequest == request, page == .voice else { return }
                let player = try AVAudioPlayer(data: data)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio)
                try session.setActive(true)
                previewPlayer = player
                guard player.play() else { throw AlphaAPIError.invalidResponse }
                while player.isPlaying {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                #endif
            } catch is CancellationError {
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled, previewRequest == request { onUnauthorized() }
            } catch {
                if !Task.isCancelled, previewRequest == request {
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
        row(text("允许 AI 陪伴", "允許 AI 陪伴", "Allow AI support"),
            detail: aiAllowed
                ? text("已允许，点此查看使用许可", "已允許，點此查看使用許可", "Allowed. Review AI permission.")
                : text("未允许，点此查看使用许可", "未允許，點此查看使用許可", "Not allowed. Review AI permission.")) { show(.consent) }
        Divider()
        toggle(text("使用过往对话", "使用過往對話", "Use conversation history"), detail: text("帮助 Nuri 记住你的偏好", "協助 Nuri 記住你的偏好", "Help Nuri remember your preferences"),
               value: Binding(get: { privacy?.history == true }, set: {
                   privacy?.history = $0
                   if !$0 { privacy?.research = false }
               }), disabled: privacy == nil || !aiAllowed && privacy?.history != true)
        toggle(text("联网搜索", "連網搜尋", "Search public sources"), detail: text("需要时搜索公开资料，提供来源", "需要時搜尋公開資料並提供來源", "Search public information and provide sources when needed"),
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
            .foregroundStyle(Color(red: 0.60, green: 0.38, blue: 0.42))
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
                Image(systemName: "chevron.right").font(.system(size: 15))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saving)
    }

    private func note(_ label: String) -> Text {
        Text(label).font(.footnote).foregroundColor(.secondary)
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
        if next == .voice { voiceChoice = AlphaVoice.selected(for: user.id) }
        page = next
        status = nil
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
        loading = ![.main, .consent, .account, .favorite, .voice].contains(page)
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
                guard page == requested, !Task.isCancelled, result.id == user.id else { return }
                profile = result
            case .children:
                let result: [SettingsChild] = try await api.get("/children", token: token)
                if page == requested, !Task.isCancelled { children = result }
            case .favorites:
                let result: [SettingsFavorite] = try await api.get("/favorites", token: token)
                if page == requested, !Task.isCancelled { favorites = result }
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
                if requested == .privacy || requested == .language { privacy = nil; serverPrivacy = nil }
                message(error.localizedDescription, error: true)
            }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !saving else { return }
        saving = true
        status = nil
        Task {
            defer { saving = false }
            do { try await work() }
            catch is CancellationError {}
            catch AlphaAPIError.unauthorized { onUnauthorized() }
            catch { message(error.localizedDescription, error: true) }
        }
    }

    private func saved() { message(text("修改已保存。", "修改已儲存。", "Changes saved.")) }

    private func saveProfile() {
        guard let profile else { return }
        let editingFamily = page == .family
        run {
            var fields = SettingsProfilePatch()
            if editingFamily {
                fields.concerns = profile.concerns
                fields.hobbies = profile.hobbies
                fields.helpPreference = profile.helpPreference
            } else {
                let name = profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                if name != user.nickname, name.unicodeScalars.count > 8,
                   name.range(of: "\\p{Han}", options: .regularExpression) != nil {
                    message(text("中文称呼最多 8 个字符。", "中文稱呼最多 8 個字元。", "A Chinese name may contain up to 8 characters."), error: true)
                    return
                }
                fields.nickname = name
                fields.city = profile.city.trimmingCharacters(in: .whitespacesAndNewlines)
                if !profile.role.isEmpty { fields.role = profile.role }
            }
            let reply: SettingsProfile = try await api.send("/auth/me", method: "PUT", token: token, body: fields)
            guard reply.id == user.id else { throw AlphaAPIError.invalidResponse }
            let verified: AlphaUser = try await api.get("/auth/me", token: token)
            guard verified.id == user.id else { throw AlphaAPIError.invalidResponse }
            self.profile = reply
            onUserUpdated(verified)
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

private struct SettingsProfile: Decodable {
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

private struct SettingsFavorite: Decodable, Identifiable {
    let id: String
    let title: String
    let typeLabel: String?
    let summary: String?
    let body: String?

    enum CodingKeys: String, CodingKey {
        case id, title, summary, body
        case typeLabel = "type_label"
    }
}

private struct SettingsChild: Decodable, Identifiable {
    let id: String
    let nickname: String
    let birthDate: String?

    enum CodingKeys: String, CodingKey {
        case id, nickname
        case birthDate = "birth_date"
    }
}

#if NURI_PUBLIC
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
#endif
