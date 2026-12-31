import AVFoundation
import SwiftUI
import WebKit

struct AlphaSavedVoiceMessage: Decodable {
    let id: String
    let role: String
    let text: String
    let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case id, role, text
        case createdAt = "created_at"
    }
}

#if !NURI_PUBLIC
@MainActor
struct AlphaRealtimeVoicePanel: View {
    let presented: Bool
    let allowed: Bool
    let onClose: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var call: AlphaRealtimeCall

    init(token: String, sessionID: String, presented: Bool, allowed: Bool, locale: String,
         onClose: @escaping () -> Void, onTranscriptSaved: @escaping ([AlphaSavedVoiceMessage]) -> Void,
         onUnauthorized: @escaping () -> Void) {
        self.presented = presented
        self.allowed = allowed
        self.onClose = onClose
        _call = StateObject(wrappedValue: AlphaRealtimeCall(token: token, sessionID: sessionID, locale: locale,
                                                           onSaved: onTranscriptSaved, onUnauthorized: onUnauthorized))
    }

    var body: some View {
        Group {
            if presented {
                GeometryReader { geometry in
                    ZStack {
                        Color(red: 44/255, green: 33/255, blue: 46/255).opacity(0.4)
                            .ignoresSafeArea()
                        panel
                            .frame(maxWidth: 380)
                            .frame(maxHeight: geometry.size.height * 0.92)
                            .padding(.horizontal, 24)
                    }
                }
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { call.requestClose() }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: presented)
        .onAppear {
            call.sceneChanged(scenePhase, allowed: allowed)
            call.setPresented(presented, allowed: allowed, dismiss: onClose)
        }
        .onChange(of: presented) { call.setPresented($0, allowed: allowed, dismiss: onClose) }
        .onChange(of: allowed) { if !$0 { call.endForNavigation(keepTranscript: false) } }
        .onChange(of: scenePhase) { call.sceneChanged($0, allowed: allowed) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            call.resumeAfterPermission()
        }
        .onDisappear { call.endForNavigation(keepTranscript: allowed, dismiss: false) }
    }

    private var panel: some View {
        ViewThatFitsPanel {
            VStack(spacing: 0) {
                AlphaVoiceOrb(mode: call.orbMode, level: call.level)
                    .padding(.bottom, 10)
                Text(call.copy("Live voice", "实时语音", "即時語音"))
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(AlphaRealtimeCall.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(call.detail)
                    .font(.system(size: 15))
                    .foregroundStyle(Color(red: 93/255, green: 80/255, blue: 96/255))
                    .lineSpacing(5)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                    .padding(.bottom, 22)
                if !call.stage.isClosing {
                    Button(action: primaryAction) {
                        Text(call.primaryTitle)
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .frame(minWidth: 150, minHeight: 48)
                            .background(Color(red: 210/255, green: 100/255, blue: 112/255), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(call.stage == .saveFailed ? "alpha-live-voice-retry"
                                             : call.stage.isInCall ? "alpha-live-voice-end" : "alpha-live-voice-start")
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 41)
            .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity)
        .background(Color(red: 1, green: 248/255, blue: 242/255),
                    in: RoundedRectangle(cornerRadius: 28))
        .overlay(alignment: .topTrailing) {
            Button(action: call.requestClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(AlphaRealtimeCall.ink)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 10)
            .padding(.trailing, 12)
            .accessibilityLabel(call.copy("Close", "关闭", "關閉"))
            .accessibilityIdentifier("alpha-live-voice-close")
        }
        .background(alignment: .topLeading) {
            if let transport = call.transport {
                AlphaVoiceTransport(view: transport)
                    .id(ObjectIdentifier(transport))
                    .frame(width: 2, height: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func primaryAction() {
        if call.stage == .saveFailed { call.retrySave() }
        else if call.stage.isInCall { call.requestClose() }
        else { call.start(allowed: allowed && scenePhase == .active) }
    }
}

// Keep the compact reference dialog on a standard phone, with a scrolling
// fallback when the window cannot fit its full contents.
private struct ViewThatFitsPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(iOS 16.0, *) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
            }
        } else {
            ScrollView { content }
                .frame(idealHeight: 382)
        }
    }
}

private struct AlphaVoiceOrb: View {
    enum Mode {
        case idle, connecting, listening, user, nuri

        var palette: ([UInt32], UInt32) {
            switch self {
            case .idle: return ([0xFBE6E8, 0xE4A0B7, 0xB978A2], 0xE99EAE)
            case .connecting: return ([0xF8E3EC, 0xD8A5D1, 0xA47DB5], 0xD1A2D2)
            case .listening: return ([0xF9E6E6, 0xE4A6C0, 0xB888B5], 0xE2A1BD)
            case .user: return ([0xFCE0CA, 0xF09B87, 0xC95F78], 0xEE998A)
            case .nuri: return ([0xF2E2FB, 0xB798DF, 0x7955A5], 0xB397DD)
            }
        }

        var speaking: Bool { self == .user || self == .nuri }
    }

    let mode: Mode
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false

    var body: some View {
        let activity = reduceMotion ? 0 : min(1, level * 0.85 + (breathing ? (mode.speaking ? 0.15 : 0.32) : 0))
        ZStack {
            Circle().fill(color(mode.palette.1))
                .frame(width: 126, height: 126)
                .opacity((mode.speaking ? 0.34 : 0.20) + activity * (mode.speaking ? 0.16 : 0.30))
                .scaleEffect(1 + 0.24 * activity)
            Circle()
                .fill(LinearGradient(colors: mode.palette.0.map(color), startPoint: UnitPoint(x: 0.14, y: 0.05),
                                     endPoint: UnitPoint(x: 0.9, y: 0.95)))
                .overlay {
                    HStack(spacing: 5) {
                        ForEach(0..<5) { index in
                            Capsule().fill(.white.opacity([0.62, 0.81, 0.97, 0.84, 0.65][index]))
                                .frame(width: 4, height: 27)
                                .scaleEffect(x: 1, y: [0.31, 0.57, 0.84, 0.64, 0.37][index] *
                                             (reduceMotion && mode.speaking ? 1.15 : 0.57 + 1.08 * activity))
                        }
                    }
                }
                .frame(width: 114, height: 114)
                .scaleEffect(1 + 0.13 * activity)
        }
        .frame(width: 158, height: 158)
        .animation(reduceMotion ? nil : .easeOut(duration: level > 0 ? 0.12 : 0.21), value: level)
        .onAppear(perform: animateBreath)
        .onChange(of: mode) { _ in animateBreath() }
        .onChange(of: reduceMotion) { _ in animateBreath() }
        .accessibilityHidden(true)
        .accessibilityIdentifier("alpha-live-voice-orb")
    }

    private func animateBreath() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { breathing = false }
        guard !reduceMotion, mode != .idle else { return }
        let duration = mode == .connecting ? 0.72 : mode == .listening ? 1.45 : 0.47
        withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) { breathing = true }
    }

    private func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
}

@MainActor
private struct AlphaVoiceTransport: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

@MainActor
private final class AlphaRealtimeCall: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    enum Stage {
        case ready, connecting, listening, speaking, permission, unavailable, ended, finishing, saving, saveFailed

        var isInCall: Bool { self == .connecting || self == .listening || self == .speaking }
        var isClosing: Bool { self == .finishing || self == .saving }
    }

    private enum ConnectionStep {
        case authorizing, preparingMicrophone, loadingClient, exchangingOffer, openingAudio
    }

    private enum ConnectionFailure {
        case preparation, signaling, audio, quota, rateLimited, authorization, voiceMismatch, speech
    }

    static let ink = Color(red: 61/255, green: 51/255, blue: 64/255)
    private static let client = AlphaAPI.baseURL.appendingPathComponent("alpha/realtime/client")
    private static let callPath = "/chat/realtime/call"
    private static let transcriptPath = "/chat/realtime/transcript"
    private static let bridgeName = "nuriAlphaVoice"

    @Published private(set) var stage: Stage = .ready
    @Published private(set) var transport: WKWebView?
    @Published private(set) var orbMode: AlphaVoiceOrb.Mode = .idle
    @Published private(set) var level: Double = 0
    @Published private var step: ConnectionStep = .preparingMicrophone
    @Published private var failure: ConnectionFailure = .preparation

    private let api = AlphaAPI()
    private let token: String
    private let sessionID: String
    private let locale: String
    private var voiceGrant: AlphaVoiceGrant?
    private var preparation: Task<Void, Never>?
    private var exchange: Task<Void, Never>?
    private let speaker = AlphaSegmentPlayer()
    private var speechTask: Task<Void, Never>?
    private var speechID: String?
    // The terminal WebKit callback can arrive after the audio task drains.
    // Stop or the next turn relinquishes this ID, not the task's defer.
    private var playbackOwnerID: String?
    private var seenSpeechIDs = Set<String>()
    private let onSaved: ([AlphaSavedVoiceMessage]) -> Void
    private let onUnauthorized: () -> Void
    private var dismiss: (() -> Void)?
    private var presented = false
    private var sceneIsActive = false
    private var awaitingMicrophone = false
    private var permissionReady = false
    private var foreground: Bool { sceneIsActive && UIApplication.shared.applicationState == .active }
    private var operation: UUID?
    private var timeout: Task<Void, Never>?
    private var clientReady = false
    private var started = false
    private var offered = false
    private var connected = false
    private var connection: VoiceConnection?
    private var transcriptPermit: VoicePermit?
    private var transcript: [VoiceEntry] = []
    private var pendingSave: VoiceTranscript?
    private var saveTask: Task<Void, Never>?
    private var meters: [String: Double] = [:]
    private var lastMeterUpdate: [String: TimeInterval] = [:]

    init(token: String, sessionID: String, locale: String,
         onSaved: @escaping ([AlphaSavedVoiceMessage]) -> Void, onUnauthorized: @escaping () -> Void) {
        self.token = token
        self.sessionID = sessionID
        let language = locale.lowercased().replacingOccurrences(of: "_", with: "-")
        self.locale = language.hasPrefix("zh")
            ? (["hant", "-tw", "-hk", "-mo"].contains(where: language.contains) ? "zh-TW" : "zh-CN")
            : "en"
        self.onSaved = onSaved
        self.onUnauthorized = onUnauthorized
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(voiceInvalidated),
                                               name: .alphaVoiceInvalidated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted),
                                               name: .alphaVoiceAudioInterrupted, object: nil)
    }

    @objc private func audioInterrupted() {
        // A route change can land before the first WAV, between parts, or
        // while only WebRTC is listening. Close the entire active call.
        guard operation != nil, stage.isInCall else { return }
        fail(.audio)
    }

    func sceneChanged(_ phase: ScenePhase, allowed: Bool) {
        sceneIsActive = phase == .active
        if !allowed || phase == .background || (!sceneIsActive && !awaitingMicrophone) {
            endForNavigation(keepTranscript: allowed)
        } else if sceneIsActive {
            resumeAfterPermission()
        }
    }

    private func microphoneReturned(_ granted: Bool, for id: UUID) {
        guard operation == id, awaitingMicrophone else { return }
        guard granted else { return finish(.permission) }
        // The system permission dialog may complete before our scene is active.
        // Never load WebRTC while a permission sheet or another app has focus.
        permissionReady = true
        armTimeout(id, seconds: 10, after: .unavailable, failure: .preparation)
        resumeAfterPermission()
    }

    func resumeAfterPermission() {
        guard let id = operation, awaitingMicrophone, permissionReady, foreground else { return }
        guard presented, voiceIsCurrent else { return fail(.authorization) }
        awaitingMicrophone = false
        permissionReady = false
        step = .loadingClient
        if transport == nil { createTransport() }
        armTimeout(id, seconds: 32, after: .unavailable, failure: .preparation)
        startClientIfReady()
    }

    @objc private func voiceInvalidated() {
        // Resolving a new provider can itself invalidate the previous one.
        // An in-flight authorization validates its own account and generation.
        if voiceGrant != nil || pendingSave != nil {
            endForNavigation(keepTranscript: false)
        }
    }

    func copy(_ english: String, _ simplified: String, _ traditional: String) -> String {
        switch locale {
        case "zh-CN": return simplified
        case "zh-TW": return traditional
        default: return english
        }
    }

    var detail: String {
        switch stage {
        case .ready:
            return copy("During the call, Nuri shares microphone audio, your saved family profile, and allowed chat context with OpenAI. The AI voice conversation is saved as text here.",
                        "通话时，Nuri 会向 OpenAI 发送麦克风音频、已保存的家庭档案和你允许使用的聊天信息。语音由 AI 生成，通话会以文字保存在这里。",
                        "通話時，Nuri 會向 OpenAI 傳送麥克風音訊、已儲存的家庭檔案和你允許使用的聊天資訊。語音由 AI 生成，通話會以文字儲存在這裡。")
        case .connecting:
            switch step {
            case .authorizing: return copy("Checking voice access…", "正在确认语音授权…", "正在確認語音授權…")
            case .preparingMicrophone: return copy("Preparing microphone…", "正在准备麦克风…", "正在準備麥克風…")
            case .loadingClient: return copy("Loading live voice…", "正在加载实时语音…", "正在載入即時語音…")
            case .exchangingOffer: return copy("Contacting Nuri…", "正在连接 Nuri…", "正在連線 Nuri…")
            case .openingAudio: return copy("Opening the audio connection…", "正在接通语音…", "正在接通語音…")
            }
        case .listening, .speaking:
            if orbMode == .user { return copy("You’re speaking", "你正在说话", "你正在說話") }
            if orbMode == .nuri { return copy("Nuri is speaking", "Nuri 正在说", "Nuri 正在說") }
            return copy("Nuri is listening", "Nuri 正在听", "Nuri 正在聽")
        case .permission:
            return copy("Allow microphone access in Settings to talk with Nuri.",
                        "请在系统设置中允许麦克风访问，再与 Nuri 对话。", "請在系統設定中允許麥克風存取，再與 Nuri 對話。")
        case .unavailable:
            switch failure {
            case .authorization:
                return copy("Check voice consent in Settings, then try again.", "请检查设置中的语音授权，再试一次。", "請檢查設定中的語音授權，再試一次。")
            case .voiceMismatch:
                return copy("The selected voice didn’t match. The call was stopped.", "通话音色不匹配，已停止通话。", "通話音色不符，已停止通話。")
            case .speech:
                return copy("Nuri couldn’t play this reply. Try again.", "这条语音回复无法播放，请重试。", "這則語音回覆無法播放，請重試。")
            case .preparation:
                return copy("Live voice couldn’t load. Try again.", "实时语音加载失败，请重试。", "即時語音載入失敗，請重試。")
            case .signaling:
                return copy("Nuri couldn’t start the call. Try again.", "Nuri 暂时无法建立通话，请重试。", "Nuri 暫時無法建立通話，請重試。")
            case .audio:
                return copy("The audio connection was interrupted. Try again.", "语音通道未能接通或已中断，请重试。", "語音通道未能接通或已中斷，請重試。")
            case .rateLimited:
                return copy("Please wait a moment before calling again.", "请稍后再拨打。", "請稍後再撥打。")
            case .quota:
                return copy("Live voice has reached its usage limit. Try again later.", "实时语音暂时达到使用上限，请稍后再试。", "即時語音暫時達到使用上限，請稍後再試。")
            }
        case .ended: return copy("Call ended. Start another when you’re ready.", "通话已结束。准备好后可以重新开始。", "通話已結束。準備好後可以重新開始。")
        case .finishing: return copy("Ending call…", "正在结束通话…", "正在結束通話…")
        case .saving: return copy("Saving the conversation to this chat…", "正在把通话内容保存到聊天…", "正在把通話內容儲存到聊天…")
        case .saveFailed: return copy("The conversation couldn’t be saved. Try again.", "通话内容未能保存，请重试。", "通話內容未能儲存，請重試。")
        }
    }

    var primaryTitle: String {
        if stage == .saveFailed { return copy("Retry saving", "重试保存", "重試儲存") }
        if stage.isInCall { return copy("End call", "结束通话", "結束通話") }
        if stage == .unavailable { return copy("Try again", "重试", "重試") }
        return copy("Start talking", "开始对话", "開始對話")
    }

    func setPresented(_ value: Bool, allowed: Bool, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        presented = value
        guard value, allowed else { return endForNavigation(keepTranscript: allowed, dismiss: false) }
        guard operation == nil else { return }
        if pendingSave?.permit.isCurrent == false { pendingSave = nil }
        stage = saveTask != nil ? .saving : pendingSave == nil ? .ready : .saveFailed
    }

    func start(allowed: Bool) {
        guard allowed, presented, foreground, operation == nil, pendingSave == nil, saveTask == nil,
              UUID(uuidString: sessionID) != nil else { return }
        let id = UUID()
        operation = id
        step = .authorizing
        stage = .connecting
        updateOrb()
        preparation = Task { [weak self] in
            guard let self else { return }
            let grant: AlphaVoiceGrant
            do {
                grant = try await AlphaVoiceAccess.shared.authorize(token: self.token)
                guard self.operation == id else { return }
                try grant.validate(token: self.token)
            } catch AlphaAPIError.unauthorized {
                guard self.operation == id else { return }
                self.finish(.ready, dismissAfter: true, keepTranscript: false)
                return self.onUnauthorized()
            } catch {
                guard self.operation == id else { return }
                return self.fail(.authorization)
            }
            guard self.foreground else { return self.endForNavigation(keepTranscript: false) }
            self.voiceGrant = grant
            self.step = .preparingMicrophone
            self.awaitingMicrophone = true
            let granted = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
            }
            self.microphoneReturned(granted, for: id)
        }
    }

    func requestClose() {
        stopSpeech()
        if stage == .saving {
            closePresentation()
            return
        }
        if stage == .finishing { return }
        guard connected, transcriptPermit != nil, let transport, let id = operation else {
            finish(.ready, dismissAfter: true)
            return
        }
        stage = .finishing
        armTimeout(id, seconds: 2.5, after: .ready, dismissAfter: true)
        transport.evaluateJavaScript("void window.nuriRealtime?.finish(); true")
    }

    func retrySave() {
        guard let pendingSave else { return }
        guard pendingSave.permit.isCurrent else {
            self.pendingSave = nil
            stage = .unavailable
            return
        }
        save(pendingSave, next: .ready, dismissAfter: true)
    }

    func endForNavigation(keepTranscript: Bool, dismiss: Bool = true) {
        guard operation != nil || presented || (!keepTranscript && pendingSave != nil) else { return }
        finish(.ready, dismissAfter: dismiss, keepTranscript: keepTranscript)
    }

    private func createTransport() {
        let view = makeTransport()
        transport = view
        view.load(URLRequest(url: Self.client, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25))
    }

    private func makeTransport() -> WKWebView {
        let userContent = WKUserContentController()
        userContent.add(VoiceBridge(owner: self), name: Self.bridgeName)
        userContent.addUserScript(WKUserScript(source: """
            window.ReactNativeWebView = Object.freeze({
              postMessage: function(data) { window.webkit.messageHandlers.nuriAlphaVoice.postMessage(data); }
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = userContent
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = webView === transport && !clientReady && action.targetFrame?.isMainFrame == true &&
            action.request.url == Self.client
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let valid = webView === transport && response.isForMainFrame && response.response.url == Self.client &&
            (response.response as? HTTPURLResponse)?.statusCode == 200 && response.response.mimeType == "text/html"
        decisionHandler(valid ? .allow : .cancel)
        if !valid && webView === transport { failClient() }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let allowed = foreground && webView.window?.windowScene?.activationState == .foregroundActive &&
            webView === transport && webView.url == Self.client && clientReady &&
            operation != nil && started && presented && stage == .connecting && type == .microphone && voiceIsCurrent &&
            trustedMainFrame(frame) && trustedOrigin(origin) &&
            AVAudioSession.sharedInstance().recordPermission == .granted
        decisionHandler(allowed ? .grant : .deny)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === transport, webView.url == Self.client else { return }
        clientReady = true
        startClientIfReady()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === transport { failClient() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === transport { failClient() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === transport { failClient() }
    }

    private func trustedOrigin(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol == "https" && origin.host == Self.client.host && (origin.port == 443 || origin.port == 0)
    }

    private func trustedMainFrame(_ frame: WKFrameInfo) -> Bool {
        frame.isMainFrame && trustedOrigin(frame.securityOrigin) &&
            (frame.request.url == nil || frame.request.url == Self.client)
    }

    private var voiceIsCurrent: Bool {
        guard let voiceGrant else { return false }
        do { try voiceGrant.validate(token: token); return true } catch { return false }
    }

    private func startClientIfReady() {
        guard let id = operation, foreground, !awaitingMicrophone, !started, clientReady, voiceIsCurrent,
              let transport, transport.url == Self.client else { return }
        started = true
        armTimeout(id, seconds: 16, after: .unavailable, failure: .preparation)
        Task { [weak self] in
            do {
                guard let self, self.operation == id, self.foreground, self.voiceIsCurrent,
                      self.transport === transport else { return }
                let started = try await transport.callAsyncJavaScript(
                    """
                    if (typeof window.nuriRealtime?.start !== "function" ||
                        typeof window.nuriRealtime?.answer !== "function" ||
                        (anna && typeof window.nuriRealtime?.playback !== "function")) return false;
                    await window.nuriRealtime.start();
                    return true;
                    """,
                    arguments: ["anna": self.voiceGrant?.voice == .annaSu], in: nil, contentWorld: .page
                )
                if started as? Bool != true, self.operation == id { self.fail(.preparation) }
            } catch {
                if self?.operation == id { self?.fail(.preparation) }
            }
        }
    }

    private func failClient() {
        if operation == nil || awaitingMicrophone { releaseTransport() }
        else { fail(connection == nil ? .preparation : .audio) }
    }

    func receive(_ message: WKScriptMessage) {
        guard let id = operation, presented, voiceIsCurrent, message.name == Self.bridgeName, message.webView === transport,
              started, clientReady, transport?.url == Self.client, trustedMainFrame(message.frameInfo),
              let body = message.body as? String, body.utf8.count <= 128 * 1024,
              let event = try? JSONDecoder().decode(VoiceEvent.self, from: Data(body.utf8)) else { return }

        switch event.type {
        case "offer":
            guard !offered && step == .loadingClient else { return }
            guard let sdp = event.sdp, Self.validSDP(sdp) else { return fail(.preparation) }
            offered = true
            step = .exchangingOffer
            armTimeout(id, seconds: 21, after: .unavailable, failure: .signaling)
            exchange = Task { [weak self] in await self?.sendOffer(sdp, manualTurns: event.manualTurns == true, for: id) }
        case "speak_text":
            guard connected, stage != .finishing, let grant = voiceGrant, grant.voice == .annaSu else { return }
            guard let requestID = event.requestId,
                  requestID.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
            else { return fail(.speech) }
            guard seenSpeechIDs.insert(requestID).inserted else { return }
            guard speechID == nil, let text = event.text, text.utf16.count <= 8192,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return playback(requestID, state: "error", operationID: id)
            }
            speak(text, requestID: requestID, grant: grant, operationID: id)
        case "stop_speech":
            if let requestID = event.requestId, requestID == playbackOwnerID { stopSpeech() }
        case "transcript", "transcript_end":
            guard transcriptPermit != nil else { return }
            if let entries = event.entries, entries.count >= transcript.count, Self.validEntries(entries) {
                transcript = entries
            }
            if stage == .finishing && event.type == "transcript_end" { finish(.ready, dismissAfter: true) }
        case "listening":
            guard connection != nil, stage != .finishing else { return }
            if !connected {
                connected = true
                armTimeout(id, seconds: 300, after: .ended)
            }
            meters["nuri"] = nil
            stage = .listening
            updateOrb()
        case "speaking":
            guard connected, stage != .finishing else { return }
            stage = .speaking
            updateOrb()
        case "activity":
            guard connected, stage != .finishing, let actor = event.actor, ["user", "nuri"].contains(actor),
                  let level = event.level, (0...1).contains(level) else { return }
            let active = event.active ?? (level >= 0.06)
            let now = ProcessInfo.processInfo.systemUptime
            if (meters[actor] != nil) == active && now - (lastMeterUpdate[actor] ?? 0) < 0.075 { return }
            lastMeterUpdate[actor] = now
            meters[actor] = active ? level : nil
            updateOrb()
        case "error":
            if stage == .finishing { finish(.ready, dismissAfter: true) }
            else if event.code == "permission" { finish(.permission) }
            else if event.code == "ended" { finish(.ended) }
            else if event.code == "playback" { fail(.speech) }
            else { fail(connection == nil ? .preparation : .audio) }
        default: break
        }
    }

    private func speak(_ text: String, requestID: String, grant: AlphaVoiceGrant, operationID: UUID) {
        speechID = requestID
        playbackOwnerID = requestID
        speechTask = Task { [weak self] in
            guard let self, self.operation == operationID, self.speechID == requestID else { return }
            defer {
                if self.operation == operationID && self.speechID == requestID {
                    self.speechID = nil
                    self.speechTask = nil
                }
            }
            do {
                try grant.validate(token: self.token)
                try await self.speaker.play(text: text, locale: self.locale, token: self.token,
                                            grant: grant, realtime: true) { [weak self] in
                    guard let self, self.speechID == requestID else { return }
                    self.playback(requestID, state: "started", operationID: operationID)
                }
                try grant.validate(token: self.token)
                guard self.speechID == requestID else { return }
                self.playback(requestID, state: "ended", operationID: operationID)
            } catch {
                guard self.operation == operationID, self.speechID == requestID, !Task.isCancelled else { return }
                self.playback(requestID, state: "error", operationID: operationID)
                if case AlphaAPIError.unauthorized = error {
                    self.finish(.ready, dismissAfter: true, keepTranscript: false)
                    self.onUnauthorized()
                }
            }
        }
    }

    private func stopSpeech() {
        playbackOwnerID = nil
        speechID = nil
        speechTask?.cancel()
        speechTask = nil
        speaker.stop()
    }

    // Queue each acknowledgement on the main frame in playback order. The
    // page only receives its own opaque request ID and the playback state.
    private func playback(_ requestID: String, state: String, operationID: UUID) {
        guard operation == operationID, stage != .finishing, voiceIsCurrent,
              let transport, transport.url == Self.client, clientReady else { return }
        if speechID == nil { playbackOwnerID = requestID }
        transport.callAsyncJavaScript(
            "window.nuriRealtime.playback(requestId, state); return true;",
            arguments: ["requestId": requestID, "state": state], in: nil, in: .page
        ) { [weak self] result in
            if case .failure = result { self?.playbackFailed(requestID, operationID: operationID) }
        }
    }

    private func playbackFailed(_ requestID: String, operationID: UUID) {
        guard operation == operationID, stage != .finishing, playbackOwnerID == requestID else { return }
        fail(.speech)
    }

    private func sendOffer(_ sdp: String, manualTurns: Bool, for id: UUID) async {
        guard operation == id, let grant = voiceGrant, voiceIsCurrent else { return }
        let anna = grant.voice == .annaSu
        guard !anna || manualTurns else { return fail(.voiceMismatch) }
        do {
            let answer: VoiceAnswer = try await api.voiceCall(path: Self.callPath, token: token, grant: grant,
                body: VoiceOffer(sdp: sdp, locale: locale, voice: grant.voice, sessionID: sessionID,
                                 manualTurns: manualTurns ? true : nil))
            if operation != id {
                if answer.connection.isValid { await hangUp(answer.connection) }
                return
            }
            guard answer.connection.isValid else { return fail(.signaling) }
            connection = answer.connection
            try grant.validate(token: token)
            guard answer.accepts(grant.voice) else { return fail(.voiceMismatch) }
            guard Self.validSDP(answer.sdp), let permit = answer.transcript, permit.isCurrent,
                  let transport else { return fail(.signaling) }
            transcriptPermit = permit
            step = .openingAudio
            armTimeout(id, seconds: 10, after: .unavailable, failure: .audio)
            let accepted = try await transport.callAsyncJavaScript(
                """
                if (!window.nuriRealtime?.answer) return false;
                if (anna) {
                    if (typeof window.nuriRealtime.playback !== "function") return false;
                    await window.nuriRealtime.answer(answerSDP, true, locale, true, "anna_su");
                } else {
                    await window.nuriRealtime.answer(answerSDP, true, locale, manualTurns);
                }
                return true;
                """,
                arguments: ["answerSDP": answer.sdp, "locale": locale, "anna": anna,
                            "manualTurns": manualTurns && answer.manualTurns == true],
                in: nil, contentWorld: .page
            )
            guard operation == id else { return }
            try grant.validate(token: token)
            if accepted as? Bool != true { fail(.audio) }
        } catch {
            guard operation == id else { return }
            switch error {
            case AlphaAPIError.unauthorized:
                finish(.ready, dismissAfter: true, keepTranscript: false)
                onUnauthorized()
            case AlphaAPIError.http(402, _):
                fail(.quota)
            case AlphaAPIError.http(429, _):
                fail(.rateLimited)
            default:
                fail(connection == nil ? .signaling : .audio)
            }
        }
    }

    private func fail(_ reason: ConnectionFailure) {
        failure = reason
        finish(.unavailable)
    }

    private func armTimeout(_ id: UUID, seconds: TimeInterval, after next: Stage, dismissAfter: Bool = false,
                            failure: ConnectionFailure? = nil) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard let self, self.operation == id else { return }
            if let failure { self.fail(failure) }
            else { self.finish(next, dismissAfter: dismissAfter) }
        }
    }

    private func releaseTransport() {
        clientReady = false
        started = false
        guard let transport else { return }
        self.transport = nil
        transport.configuration.userContentController.removeScriptMessageHandler(forName: Self.bridgeName)
        transport.navigationDelegate = nil
        transport.uiDelegate = nil
        transport.evaluateJavaScript("void window.nuriRealtime?.close(); true")
        transport.setMicrophoneCaptureState(.none, completionHandler: nil)
        transport.stopLoading()
    }

    private func finish(_ next: Stage, dismissAfter: Bool = false, keepTranscript: Bool = true) {
        let proof = connection
        let entries = transcript
        let permit = transcriptPermit
        operation = nil
        preparation?.cancel()
        preparation = nil
        exchange?.cancel()
        exchange = nil
        voiceGrant = nil
        stopSpeech()
        seenSpeechIDs.removeAll()
        timeout?.cancel()
        timeout = nil
        awaitingMicrophone = false
        permissionReady = false
        offered = false
        connected = false
        connection = nil
        transcriptPermit = nil
        transcript = []
        meters = [:]
        lastMeterUpdate = [:]
        releaseTransport()

        if let proof { Task { await hangUp(proof) } }
        if !keepTranscript {
            saveTask?.cancel()
            saveTask = nil
            pendingSave = nil
        }
        if keepTranscript, let proof, let permit, permit.isCurrent, !entries.isEmpty {
            let job = VoiceTranscript(sessionID: sessionID, callID: proof.id, permit: permit, entries: entries)
            pendingSave = job
            save(job, next: next, dismissAfter: dismissAfter)
        } else if saveTask == nil {
            stage = next
        }
        updateOrb()
        if dismissAfter && (saveTask == nil || proof == nil) { closePresentation() }
    }

    private func closePresentation() {
        guard presented else { return }
        presented = false
        dismiss?()
    }

    private func hangUp(_ connection: VoiceConnection) async {
        try? await api.delete(Self.callPath, token: token, timeout: 5, body: connection)
    }

    private func save(_ job: VoiceTranscript, next: Stage, dismissAfter: Bool) {
        guard saveTask == nil else { return }
        stage = .saving
        saveTask = Task {
            defer { if !Task.isCancelled { saveTask = nil } }
            for _ in 0..<2 where !Task.isCancelled && job.permit.isCurrent {
                do {
                    let result: VoiceSavedTranscript = try await api.send(Self.transcriptPath, token: token,
                                                                         timeout: 7, body: job)
                    try Task.checkCancellation()
                    guard !result.messages.isEmpty, result.messages.allSatisfy(Self.validSavedMessage) else { continue }
                    pendingSave = nil
                    onSaved(result.messages)
                    stage = next
                    if dismissAfter { closePresentation() }
                    return
                } catch AlphaAPIError.unauthorized {
                    handleSaveUnauthorized(callID: job.callID)
                    return
                } catch AlphaAPIError.http(let status, _) where status >= 400 && status < 500 && status != 408 {
                    break
                } catch { /* A retry uses the same provider item IDs. */ }
            }
            if !Task.isCancelled { stage = .saveFailed }
        }
    }

    private func handleSaveUnauthorized(callID: String) {
        guard !Task.isCancelled, pendingSave?.callID == callID else { return }
        pendingSave = nil
        stage = .ready
        closePresentation()
        onUnauthorized()
    }

    private func updateOrb() {
        let user = meters["user"], nuri = meters["nuri"]
        if let user { orbMode = .user; level = user }
        else if let nuri { orbMode = .nuri; level = nuri }
        else {
            orbMode = stage == .speaking ? .nuri : stage == .listening ? .listening : stage == .connecting ? .connecting : .idle
            level = 0
        }
    }

    private static func validSDP(_ value: String) -> Bool {
        value.utf8.count <= 65_536 && (value.hasPrefix("v=0\r\n") || value.hasPrefix("v=0\n"))
    }

    private static func validEntries(_ entries: [VoiceEntry]) -> Bool {
        guard entries.count <= 256 else { return false }
        var previous = -1
        var seen = Set<String>()
        for entry in entries {
            guard entry.itemID.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil,
                  seen.insert(entry.itemID).inserted,
                  entry.order > previous && entry.order <= 65_535,
                  ["user", "ai"].contains(entry.role),
                  !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.text.unicodeScalars.count <= 2048 else { return false }
            previous = entry.order
        }
        return true
    }

    private static func validSavedMessage(_ value: AlphaSavedVoiceMessage) -> Bool {
        !value.id.isEmpty && ["user", "ai"].contains(value.role) && !value.text.isEmpty
    }
}

@MainActor
private final class VoiceBridge: NSObject, WKScriptMessageHandler {
    weak var owner: AlphaRealtimeCall?

    init(owner: AlphaRealtimeCall) { self.owner = owner }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
}

private struct VoiceOffer: Encodable {
    let sdp: String
    let locale: String
    let voice: AlphaVoice
    let sessionID: String
    let manualTurns: Bool?
    let shareProfile = true
    let shareContext = true
    let saveTranscript = true

    enum CodingKeys: String, CodingKey {
        case sdp, locale, voice
        case sessionID = "session_id"
        case manualTurns = "manual_turns"
        case shareProfile = "share_profile"
        case shareContext = "share_context"
        case saveTranscript = "save_transcript"
    }
}

private struct VoiceConnection: Codable {
    let id: String
    let proof: String
    let expires: Int64

    var isValid: Bool {
        id.range(of: #"^rtc_[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil &&
            VoicePermit(proof: proof, expires: expires).isCurrent
    }
}

private struct VoicePermit: Decodable {
    let proof: String
    let expires: Int64

    var isCurrent: Bool {
        proof.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil &&
            TimeInterval(expires) > Date().timeIntervalSince1970
    }
}

private struct VoiceAnswer: Decodable {
    let sdp: String
    let connection: VoiceConnection
    let transcript: VoicePermit?
    let manualTurns: Bool?
    let voice: String?

    func accepts(_ expected: AlphaVoice) -> Bool {
        // Legacy OpenAI call responses omit voice. Anna must confirm both
        // the selected voice and client-managed turns explicitly.
        if expected == .annaSu { return voice == expected.rawValue && manualTurns == true }
        return voice == nil || voice == expected.rawValue
    }

    enum CodingKeys: String, CodingKey {
        case sdp, connection, transcript, voice
        case manualTurns = "manual_turns"
    }
}

private struct VoiceEvent: Decodable {
    let type: String
    let sdp: String?
    let manualTurns: Bool?
    let entries: [VoiceEntry]?
    let actor: String?
    let active: Bool?
    let level: Double?
    let code: String?
    let requestId: String?
    let text: String?
}

private struct VoiceEntry: Codable {
    let itemID: String
    let order: Int
    let role: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case order, role, text
        case itemID = "item_id"
    }
}

private struct VoiceTranscript: Encodable {
    let sessionID: String
    let callID: String
    let permit: VoicePermit
    let entries: [VoiceEntry]

    enum CodingKeys: String, CodingKey {
        case entries, expires, proof
        case sessionID = "session_id"
        case callID = "call_id"
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sessionID, forKey: .sessionID)
        try fields.encode(callID, forKey: .callID)
        try fields.encode(permit.proof, forKey: .proof)
        try fields.encode(permit.expires, forKey: .expires)
        try fields.encode(entries, forKey: .entries)
    }
}

private struct VoiceSavedTranscript: Decodable {
    let messages: [AlphaSavedVoiceMessage]
}
#endif
