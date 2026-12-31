import AVFoundation
import Combine
import UIKit

extension Notification.Name {
    static let alphaVoiceAudioInterrupted = Notification.Name("nuri.alpha.voice.interrupted")
    static let alphaVoiceInvalidated = Notification.Name("nuri.alpha.voice.invalidated")
}

enum AlphaVoiceError: LocalizedError {
    case configuration, declined, mismatch

    var errorDescription: String? {
        switch self {
        case .configuration:
            return AlphaLanguage.text("暂时无法确认语音服务，请重试。", "Unable to verify the voice service. Please try again.")
        case .declined:
            return AlphaLanguage.text("语音未获授权，可在设置中的 Nuri 声音开启。", "Voice access is off. Allow it in Settings → Nuri voice.")
        case .mismatch:
            return AlphaLanguage.text("返回的音色不匹配，已停止播放。", "The voice did not match. Playback stopped.")
        }
    }
}

// A grant is deliberately short-lived. It carries neither the token nor a reusable credential.
struct AlphaVoiceGrant: Equatable, Sendable {
    let voice: AlphaVoice
    fileprivate let generation: UUID

    @MainActor func validate(token: String) throws {
        try AlphaVoiceAccess.shared.validate(self, token: token)
    }

    func apply(to request: inout URLRequest) {
        if voice == .annaSu {
            request.setValue(AlphaVoiceAccess.version, forHTTPHeaderField: "X-Nuri-Voice-Consent")
        }
    }

    func check(_ response: HTTPURLResponse) throws {
        guard response.value(forHTTPHeaderField: "X-Nuri-Voice") == voice.rawValue else {
            throw AlphaVoiceError.mismatch
        }
    }
}

@MainActor
final class AlphaVoiceAccess: ObservableObject {
    static let shared = AlphaVoiceAccess()
    nonisolated static let version = "elevenlabs-v1"
    @Published private(set) var selected: AlphaVoice?
    @Published private(set) var approved = false
    private var generation = UUID()
    private var userID = ""
    private var token = ""
    private var language: String?
    private var jobs: [UUID: () -> Void] = [:]
    private var prompt: (id: UUID, alert: UIAlertController, answer: CheckedContinuation<Bool, Never>)?
    private var audioEvents: AnyCancellable?
    private init() {
        let center = NotificationCenter.default
        let interruptions = center.publisher(for: AVAudioSession.interruptionNotification).filter {
            $0.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
        }
        let unplugged = center.publisher(for: AVAudioSession.routeChangeNotification).filter {
            $0.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        }
        // Stop queued segments as well as the current one, without revoking consent.
        audioEvents = interruptions.merge(with: unplugged).receive(on: DispatchQueue.main).sink { _ in
            NotificationCenter.default.post(name: .alphaVoiceAudioInterrupted, object: nil)
        }
    }

    private var consentKey: String { "nuri.alpha.voice.\(Self.version).\(userID)" }
    private var canUseAI: Bool {
        !userID.isEmpty && UserDefaults.standard.bool(forKey: Alpha0Style.consentKey(userID))
    }

    func bind(userID: String?, token: String?, language: String?) {
        let account = userID ?? "", session = token ?? ""
        self.language = language
        guard self.userID != account || self.token != session else { return }
        self.userID = account
        self.token = session
        selected = nil
        approved = canUseAI && UserDefaults.standard.bool(forKey: consentKey)
        invalidate()
    }

    func setApproval(_ value: Bool, token: String) {
        guard !token.isEmpty, self.token == token, !userID.isEmpty else { return }
        if value && (!canUseAI || selected != .annaSu) { return }
        UserDefaults.standard.set(value, forKey: consentKey)
        approved = value
        if !value { invalidate() }
    }

    private func invalidate() {
        generation = UUID()
        let work = jobs
        jobs.removeAll()
        for cancel in work.values { cancel() }
        if let prompt { resolve(prompt.id, allow: false) }
        NotificationCenter.default.post(name: .alphaVoiceInvalidated, object: nil)
    }

    private func check(_ token: String, generation: UUID) throws {
        try Task.checkCancellation()
        guard !token.isEmpty, self.token == token, self.generation == generation else { throw CancellationError() }
        guard canUseAI else { throw AlphaVoiceError.declined }
    }

    fileprivate func validate(_ grant: AlphaVoiceGrant, token: String) throws {
        try check(token, generation: grant.generation)
        guard selected == grant.voice else { throw AlphaVoiceError.mismatch }
        if grant.voice == .annaSu && !(approved && UserDefaults.standard.bool(forKey: consentKey)) {
            throw AlphaVoiceError.declined
        }
    }

    // Cancel in-flight URLSession work even if its originating view is no longer mounted.
    func perform<T>(token: String, grant: AlphaVoiceGrant? = nil,
                    operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let epoch = generation, id = UUID()
        try check(token, generation: epoch)
        if let grant { try validate(grant, token: token) }
        let job = Task {
            try check(token, generation: epoch)
            return try await operation()
        }
        jobs[id] = { job.cancel() }
        defer { jobs[id] = nil }
        let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        try check(token, generation: epoch)
        if let grant { try validate(grant, token: token) }
        return result
    }

    private struct Config: Decodable {
        let voice: String
        let provider: String
        let consent_version: String?
    }

    @discardableResult
    func refresh(token: String) async throws -> AlphaVoice {
        let config: Config = try await perform(token: token) {
            try await AlphaAPI().get("/voice/config", token: token)
        }
        let voice: AlphaVoice
        switch (config.voice, config.provider, config.consent_version) {
        case ("anna_su", "elevenlabs", Self.version): voice = .annaSu
        case ("marin", "openai", nil): voice = .marin
        default:
            selected = nil
            invalidate()
            throw AlphaVoiceError.configuration
        }
        if let old = selected, old != voice { invalidate() }
        selected = voice
        return voice
    }

    func authorize(token: String) async throws -> AlphaVoiceGrant {
        let voice = try await refresh(token: token)
        let epoch = generation
        if voice == .annaSu && !approved {
            let allowed = await ask()
            try check(token, generation: epoch)
            guard allowed else { throw AlphaVoiceError.declined }
            setApproval(true, token: token)
        }
        let grant = AlphaVoiceGrant(voice: voice, generation: epoch)
        try validate(grant, token: token)
        return grant
    }

    static func disclosure(_ locale: String) -> String {
        switch locale {
        case "zh-CN": return "使用 Anna Su 时，Nuri 会将需要朗读的文字（包括聊天回复、文章和实时语音回复）发送给 ElevenLabs 生成语音。可随时在「设置 → Nuri 声音」撤回同意。"
        case "zh-TW": return "使用 Anna Su 時，Nuri 會將需要朗讀的文字（包括聊天回覆、文章和即時語音回覆）傳送給 ElevenLabs 產生語音。可隨時在「設定 → Nuri 聲音」撤回同意。"
        default: return "For Anna Su, Nuri sends text to be spoken, including chat replies, articles and live responses, to ElevenLabs to generate audio. You can withdraw consent in Settings → Nuri voice."
        }
    }

    // Playback can originate in a nested reader, call or settings sheet.
    private func ask() async -> Bool {
        guard prompt == nil, !Task.isCancelled,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        guard !(top is UIAlertController), !top.isBeingDismissed, top.viewIfLoaded?.window != nil else { return false }
        let locale = AlphaSettingsLanguage.effective(userID: userID, accountLanguage: language)
        let id = UUID()
        let alert = UIAlertController(title: "Anna Su · ElevenLabs", message: Self.disclosure(locale), preferredStyle: .alert)
        let allow = locale == "en" ? "Agree" : "同意"
        let cancel = locale == "en" ? "Not now" : (locale == "zh-TW" ? "暫不使用" : "暂不使用")
        alert.addAction(UIAlertAction(title: cancel, style: .cancel) { [weak self] _ in self?.resolve(id, allow: false) })
        alert.addAction(UIAlertAction(title: allow, style: .default) { [weak self] _ in self?.resolve(id, allow: true) })
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { answer in
                prompt = (id, alert, answer)
                top.present(alert, animated: true)
            }
        }, onCancel: {
            Task { @MainActor in AlphaVoiceAccess.shared.resolve(id, allow: false) }
        })
    }

    private func resolve(_ id: UUID, allow: Bool) {
        guard let active = prompt, active.id == id else { return }
        prompt = nil
        if !allow && !active.alert.isBeingDismissed { active.alert.dismiss(animated: false) }
        active.answer.resume(returning: allow)
    }
}

#if !NURI_PUBLIC
// Ordered, non-caching playback for text with no server edition. The reader
// owns edition-bound playback and its own seekable buffer.
@MainActor
final class AlphaSegmentPlayer: NSObject, AVAudioPlayerDelegate {
    private var run = UUID()
    private var player: AVAudioPlayer?
    private var completion: CheckedContinuation<Void, Error>?
    private var fetch: Task<AlphaNarrationPart, Error>?
    private var ownsSession = false
    private var observer: AnyCancellable?
    private var interruption: AnyCancellable?

    override init() {
        super.init()
        observer = NotificationCenter.default.publisher(for: .alphaVoiceInvalidated).sink { [weak self] _ in
            self?.stop()
        }
        interruption = NotificationCenter.default.publisher(for: .alphaVoiceAudioInterrupted).sink { [weak self] _ in
            self?.stop()
        }
    }

    // The API limits both text length and part count. CJK can split at a
    // pause after only 77 scalars, so 12k scalars may exceed 121 parts.
    nonisolated static let proseLimit = 7_200

    nonisolated static func chunks(_ text: String) -> [String] {
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        var result = [String]()
        while start < scalars.endIndex {
            var end = scalars.index(start, offsetBy: proseLimit, limitedBy: scalars.endIndex) ?? scalars.endIndex
            if end < scalars.endIndex {
                let boundary = scalars.index(end, offsetBy: -600)
                if let split = scalars[boundary..<end].lastIndex(where: { "。！？.!?\n".unicodeScalars.contains($0) }) {
                    end = scalars.index(after: split)
                }
            }
            result.append(String(scalars[start..<end]))
            start = end
        }
        return result
    }

    func play(text: String, locale: String, token: String, grant: AlphaVoiceGrant,
              realtime: Bool = false, started: @escaping () -> Void) async throws {
        stop()
        let current = run
        try grant.validate(token: token)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AlphaAPIError.invalidRequest }
        var began = false
        defer { if run == current { stop() } }
        try await withTaskCancellationHandler(operation: {
            for chunk in Self.chunks(text) where !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var index = 0, count = 1
                while index < count {
                    try grant.validate(token: token)
                    guard current == run else { throw CancellationError() }
                    let job = Task { [index] in
                        try await AlphaAPI().downloadNarrationPart(text: chunk, locale: locale, voice: grant.voice,
                            part: index, token: token, grant: grant)
                    }
                    fetch = job
                    let part = try await job.value
                    guard current == run else { throw CancellationError() }
                    fetch = nil
                    try grant.validate(token: token)
                    guard index == 0 || count == part.count else { throw AlphaAPIError.invalidResponse }
                    count = part.count
                    let audio = try AVAudioPlayer(contentsOf: part.file)
                    if !realtime && !began {
                        let session = AVAudioSession.sharedInstance()
                        try session.setCategory(.playback, mode: .spokenAudio)
                        try session.setActive(true)
                        ownsSession = true
                    }
                    audio.delegate = self
                    player = audio
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        completion = continuation
                        guard audio.play(), audio.isPlaying else {
                            finish(audio, success: false)
                            return
                        }
                        if !began { began = true; started() }
                    }
                    withExtendedLifetime(part) {}
                    index += 1
                }
            }
            guard run == current else { throw CancellationError() }
            try grant.validate(token: token)
        }, onCancel: { [weak self] in
            Task { @MainActor in if self?.run == current { self?.stop() } }
        })
    }

    func stop() {
        run = UUID()
        fetch?.cancel()
        fetch = nil
        player?.delegate = nil
        player?.stop()
        player = nil
        completion?.resume(throwing: CancellationError())
        completion = nil
        if ownsSession { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        ownsSession = false
    }

    private func finish(_ audio: AVAudioPlayer, success: Bool) {
        guard player === audio else { return }
        player = nil
        if success { completion?.resume() } else { completion?.resume(throwing: AlphaAPIError.invalidResponse) }
        completion = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in finish(player, success: flag) }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in finish(player, success: false) }
    }
}
#endif
