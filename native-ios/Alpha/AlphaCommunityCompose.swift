import SwiftUI
import AVFoundation

@MainActor
struct AlphaCommunityCompose: View {
    enum Target: Equatable {
        case question
        case response(deliveryID: String, question: String, expectedVersion: Int?)

        var isQuestion: Bool { self == .question }
        var characterLimit: Int { isQuestion ? 1_000 : 2_000 }
    }

    let target: Target
    let token: String
    let language: String
    let canShareQuestion: () -> Bool
    let onUnauthorized: () -> Void
    let openMyQuestions: (() -> Void)?
    let onSent: (String) -> Void

    init(target: Target, token: String, language: String, canShareQuestion: @escaping () -> Bool,
         onUnauthorized: @escaping () -> Void, openMyQuestions: (() -> Void)? = nil,
         onSent: @escaping (String) -> Void) {
        self.target = target
        self.token = token
        self.language = language
        self.canShareQuestion = canShareQuestion
        self.onUnauthorized = onUnauthorized
        self.openMyQuestions = openMyQuestions
        self.onSent = onSent
    }

    @State private var resultID: String?
    @State private var recipientCount: Int?
    @State private var finished = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var voiceID: UUID?
    @State private var voiceJob: Task<Void, Never>?
    @State private var recorder: AVAudioRecorder?
    @State private var recordingEnded = false
    @State private var transcribing = false

    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var anonymous = false
    @State private var showChildAge = false
    @State private var profile: ProfileState = .loading
    @State private var editingProfile = false
    @State private var reviewing = false
    @State private var sending = false
    @State private var polishing = false
    @State private var polish: PolishResult.Polish?
    @State private var usePolish = false
    @State private var pending: Submission?
    @State private var message: String?

    private enum ProfileState {
        case loading, available, missing, failed
    }

    private let api = AlphaAPI()
    private let canvas = Color(red: 1, green: 0.976, blue: 0.953)
    private let ink = Color(red: 0.149, green: 0.106, blue: 0.271)
    private let coral = Color(red: 0.88, green: 0.44, blue: 0.48)

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selectedPolish: PolishResult.Polish? { usePolish ? polish : nil }
    private var bodyToSend: String { selectedPolish?.text ?? trimmedDraft }
    private var draftCount: Int { trimmedDraft.unicodeScalars.count }
    private var validDraft: Bool { (1...target.characterLimit).contains(draftCount) }
    private var validSelection: Bool { (1...target.characterLimit).contains(bodyToSend.unicodeScalars.count) }
    private var title: String {
        target.isQuestion ? text("向家长提问", "Ask parents") : text("回复这个问题", "Answer this question")
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if sending || resultID != nil {
                        receipt
                    } else {
                        form
                    }
                }
                .padding(20)
            }
            .foregroundStyle(ink)
            .background(canvas.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if resultID == nil && !sending {
                        Button(text("取消", "Cancel")) { dismiss() }
                            .disabled(pending != nil)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(sending || pending != nil || resultID != nil)
        .task { await loadProfile() }
        .onDisappear { discardVoice() }
        .onChange(of: scenePhase) { phase in
            if phase == .background || (phase != .active && (recorder != nil || transcribing)) {
                discardVoice()
            }
        }
        .sheet(isPresented: $editingProfile) {
            AlphaCommunityProfileEditor(token: token, language: language, onUnauthorized: onUnauthorized) {
                profile = .available
                message = nil
            }
        }
    }

    @ViewBuilder
    private var form: some View {
        if case .response(_, let question, _) = target {
            Text(question)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 18))
        }
        if profile != .available {
            profileStatus
        } else if reviewing {
            review
        } else {
            editor
        }
        if let message {
            Text(message)
                .font(.footnote)
                .foregroundStyle(ink)
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityIdentifier("final-bottle-send-error")
        }
    }

    private var receipt: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                Text(sending ? text("正在发送", "Sending")
                     : target.isQuestion ? text("发送成功", "Sent successfully") : text("你的经验已经送到了", "Your experience has been shared"))
                    .font(.system(size: 20, weight: .medium))
                Group {
                    if sending { ProgressView().scaleEffect(1.4) }
                    else {
                        Image(systemName: "checkmark.circle").font(.system(size: 48))
                            .foregroundStyle(coral)
                    }
                }.frame(width: 128, height: 128)
                if !sending {
                    Text(receiptDescription).font(.system(size: 14))
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(24).frame(maxWidth: 354)
            .background(Color.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 28))
            .shadow(color: ink.opacity(0.09), radius: 8, y: 2)
            .accessibilityIdentifier(sending ? "final-community-sending" : "final-community-sent")
            if !sending {
                HStack {
                    if target.isQuestion, openMyQuestions != nil {
                        AlphaFriendsButton(text("我的问题", "My questions"), secondary: true) { finish(openList: true) }
                            .accessibilityIdentifier("final-bottle-sent-my-questions")
                    }
                    AlphaFriendsButton(text("完成", "Done")) { finish(openList: false) }
                        .accessibilityIdentifier("final-bottle-sent-done")
                }
            }
        }
        .padding(.top, 60)
        .frame(maxWidth: .infinity)
    }

    private var receiptDescription: String {
        if !target.isQuestion {
            return text("谢谢你，把自己走过的路分享给另一位家长。", "Thank you for sharing your experience with another parent.")
        }
        guard let count = recipientCount else {
            return text("问题已保存，暂时无法确认送达人数。", "Your question was saved. Recipient count unavailable.")
        }
        if count == 0 {
            return text("社区里暂时没有能收到这个问题的家长。", "No parents can receive this question yet.")
        }
        return text("已送达 \(count) 位家长，请静静等待回复。", "Delivered to \(count) \(count == 1 ? "parent" : "parents"). Please wait for replies.")
    }

    private func finish(openList: Bool) {
        guard let resultID, !sending, !finished else { return }
        finished = true
        dismiss()
        onSent(resultID)
        if openList { openMyQuestions?() }
    }

    @ViewBuilder
    private var profileStatus: some View {
        switch profile {
        case .loading:
            ProgressView(text("正在读取社区档案…", "Loading your community profile…"))
        case .missing:
            VStack(alignment: .leading, spacing: 16) {
                Text(text("先建立你的社区档案，其他家长才能看到你的问题或回复。", "Create your community profile before posting a question or reply."))
                Button(text("建立社区档案", "Create community profile")) { editingProfile = true }
                    .buttonStyle(.borderedProminent)
                    .tint(coral)
                    .accessibilityIdentifier("alpha0-community-create-profile")
            }
        case .failed:
            Button(text("重新加载社区档案", "Reload community profile")) { Task { await loadProfile() } }
        case .available:
            EmptyView()
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.isQuestion ? text("你想问什么？", "What do you want to ask?") : text("分享你的经验", "Share your experience"))
                .font(.headline)
            TextEditor(text: $draft)
                .padding(8)
                .frame(minHeight: 160)
                .background(.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
                .accessibilityLabel(title)
            HStack {
                Text("\(draftCount) / \(target.characterLimit)")
                    .font(.caption)
                    .foregroundStyle(draftCount > target.characterLimit ? .red : .secondary)
                Spacer(minLength: 4)
                voiceControl
            }
            if target.isQuestion {
                Toggle(text("匿名提问", "Ask anonymously"), isOn: $anonymous)
                Toggle(text("显示孩子的年龄", "Show my child's age"), isOn: $showChildAge)
            }
            Button {
                reviewing = true
                message = nil
            } label: {
                actionLabel(text("预览", "Preview"))
            }
            .buttonStyle(.borderedProminent)
            .tint(coral)
            .disabled(!validDraft || voiceID != nil)
        }
    }

    @ViewBuilder
    private var voiceControl: some View {
        if let id = voiceID {
            if let recorder {
                Button(recordingEnded ? text("转写", "Transcribe") : text("停止并转写", "Stop and transcribe")) {
                    voiceJob?.cancel()
                    voiceJob = Task { await transcribe(recorder, id: id) }
                }
                .accessibilityIdentifier("alpha-bottle-voice-transcribe")
                .frame(minHeight: 44)
            } else {
                ProgressView(transcribing ? text("正在转写…", "Transcribing…") : text("正在准备…", "Preparing…"))
            }
            Button(text("取消", "Cancel")) { discardVoice() }
                .frame(minHeight: 44)
        } else if canShareQuestion() {
            Button {
                guard voiceID == nil, canShareQuestion(), scenePhase == .active else { return }
                let id = UUID()
                voiceID = id
                message = nil
                voiceJob = Task { await recordVoice(id) }
            } label: {
                Image(systemName: "mic").font(.title3).frame(width: 44, height: 44)
            }
            .accessibilityLabel(text("语音输入", "Voice input"))
            .accessibilityIdentifier("final-question-mic")
        }
    }

    private func recordVoice(_ id: UUID) async {
        let audio = AVAudioSession.sharedInstance()
        let granted = await withCheckedContinuation { reply in
            audio.requestRecordPermission { reply.resume(returning: $0) }
        }
        guard !Task.isCancelled, voiceID == id else { return }
        guard granted, scenePhase == .active, canShareQuestion() else {
            if !granted { message = text("请在设置中允许使用麦克风。", "Allow microphone access in Settings.") }
            discardVoice()
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString + ".m4a")
        do {
            try audio.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
            try audio.setActive(true)
            let value = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24_000
            ])
            guard value.record(forDuration: 120) else { throw AlphaAPIError.invalidResponse }
            recorder = value
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            guard !Task.isCancelled, voiceID == id, recorder === value else { return }
            value.stop()
            recordingEnded = true
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            try? FileManager.default.removeItem(at: url)
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            message = text("无法开始录音，请重试。", "Could not start recording. Try again.")
            discardVoice()
        }
    }

    private func transcribe(_ value: AVAudioRecorder, id: UUID) async {
        guard voiceID == id, !Task.isCancelled, recorder === value else { return }
        value.stop()
        recorder = nil
        transcribing = true
        if !recordingEnded {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        defer {
            if voiceID == id {
                voiceID = nil
                voiceJob = nil
                transcribing = false
                recordingEnded = false
            }
        }
        do {
            let bytes: Data
            do {
                defer { try? FileManager.default.removeItem(at: value.url) }
                bytes = try Data(contentsOf: value.url)
            }
            guard !bytes.isEmpty, bytes.count <= 1_000_000, canShareQuestion(), scenePhase == .active else {
                throw AlphaAPIError.invalidRequest
            }
            struct Speech: Encodable {
                let client_request_id: String
                let audio_base64: String
                let locale: String
                let ai_consent_version: String
            }
            struct SpeechResult: Decodable { let draft_text: String }
            let body = Speech(client_request_id: id.uuidString.lowercased(),
                              audio_base64: "data:audio/mp4;base64," + bytes.base64EncodedString(),
                              locale: AlphaFriendCopy(language: language).serverLanguage,
                              ai_consent_version: AlphaAPI.aiConsentVersion)
            let result: SpeechResult = try await api.send("/community/v1/transcriptions", token: token, timeout: 45, body: body)
            guard !Task.isCancelled, voiceID == id, canShareQuestion(), scenePhase == .active else { return }
            let line = result.draft_text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { throw AlphaAPIError.invalidResponse }
            draft = [draft, line].filter { !$0.isEmpty }.joined(separator: " ")
        } catch {
            guard !Task.isCancelled, voiceID == id else { return }
            if let failure = error as? AlphaAPIError, case .unauthorized = failure { onUnauthorized() }
            else { message = text("未能转写，请重试或输入文字。", "Could not transcribe. Try again or type instead.") }
        }
    }

    private func discardVoice() {
        voiceJob?.cancel()
        voiceJob = nil
        voiceID = nil
        transcribing = false
        if let recorder {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
            if !recordingEnded {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        recorder = nil
        recordingEnded = false
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(text("发送预览", "Preview before sending"))
                .font(.headline)
            if target.isQuestion && canShareQuestion() && pending == nil {
                if polish != nil {
                    Picker(text("使用版本", "Version to send"), selection: $usePolish) {
                        Text(text("原文", "Original")).tag(false)
                        Text(text("润色版", "Polished")).tag(true)
                    }
                    .pickerStyle(.segmented)
                } else {
                    Button(text("用 AI 润色", "Polish with AI")) { Task { await requestPolish() } }
                        .disabled(polishing)
                }
            }
            if polishing { ProgressView(text("正在润色…", "Polishing…")) }
            Text(bodyToSend)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
            if target.isQuestion {
                Text(anonymous ? text("匿名提问", "Anonymous question") : text("显示社区昵称", "Show community name"))
                Text(showChildAge ? text("显示孩子的年龄", "Show my child's age") : text("隐藏孩子的年龄", "Hide my child's age"))
            }
            Button {
                Task { await submit() }
            } label: {
                actionLabel(sending ? text("正在发送…", "Sending…") : pending == nil ? text("发送", "Send") : text("重试发送", "Retry sending"))
            }
            .buttonStyle(.borderedProminent)
            .tint(coral)
            .disabled(sending || polishing || !validSelection)
            if pending == nil {
                Button(text("返回编辑", "Back to editing")) {
                    reviewing = false
                    polish = nil
                    usePolish = false
                    message = nil
                }
                .disabled(polishing)
            } else if !sending {
                Button(text("关闭预览", "Close preview")) { dismiss() }
            }
        }
    }

    private func actionLabel(_ label: String) -> some View {
        Text(label)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
    }

    private func loadProfile() async {
        profile = .loading
        message = nil
        do {
            let result: ProfileResult = try await api.get("/community/v1/profiles/me", token: token)
            profile = result.exists ? .available : .missing
        } catch is CancellationError {
            return
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch {
            profile = .failed
            message = error.localizedDescription
        }
    }

    private func requestPolish() async {
        guard target.isQuestion, reviewing, pending == nil, !polishing, !sending, validDraft, canShareQuestion() else { return }
        polishing = true
        message = nil
        defer { polishing = false }
        do {
            let result: PolishResult = try await api.send(
                "/community/v1/question-polishes", token: token,
                body: PolishRequest(text: trimmedDraft, language: language, clientRequestID: UUID().uuidString)
            )
            polish = result.polish
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch {
            message = error.localizedDescription
        }
    }

    private func submit() async {
        guard resultID == nil, reviewing, !sending, !polishing, validSelection else { return }
        if target.isQuestion && !canShareQuestion() {
            message = text("请先在设置中允许使用 Nuri AI，再发送漂流瓶问题。", "Allow Nuri AI in Settings before sending a question.")
            return
        }
        let submission = pending ?? Submission(
            body: bodyToSend, polishID: selectedPolish?.id, language: language,
            anonymous: anonymous, showChildAge: showChildAge, requestID: UUID().uuidString
        )
        sending = true
        pending = submission
        message = nil
        defer { sending = false }
        do {
            let sentID: String
            switch target {
            case .question:
                let result: QuestionResult = try await api.send(
                    "/community/v1/questions", token: token, body: QuestionRequest(submission: submission)
                )
                sentID = result.question.id
                recipientCount = result.delivery?.verifiedCount
            case .response(let deliveryID, _, let expectedVersion):
                guard let uuid = UUID(uuidString: deliveryID) else { throw AlphaAPIError.invalidRequest }
                let result: ResponseResult = try await api.send(
                    "/community/v1/question-deliveries/\(uuid.uuidString.lowercased())/responses", token: token,
                    body: ResponseRequest(submission: submission, expectedVersion: expectedVersion)
                )
                sentID = result.reply.id
            }
            guard !Task.isCancelled, pending?.requestID == submission.requestID,
                  UUID(uuidString: sentID) != nil else { throw AlphaAPIError.invalidResponse }
            pending = nil
            resultID = sentID
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch let AlphaAPIError.http(status, _) where (400..<500).contains(status) && status != 408 {
            if status != 409 { pending = nil }
            message = AlphaAPIError.http(status: status, code: nil).localizedDescription
        } catch AlphaAPIError.invalidRequest {
            pending = nil
            message = AlphaAPIError.invalidRequest.localizedDescription
        } catch {
            message = text("暂时无法确认是否发送成功，请重试同一条消息。", "We couldn't confirm that your message was sent. Retry the same message.")
        }
    }

    private func text(_ chinese: String, _ english: String) -> String {
        AlphaFriendCopy(language: language)(chinese, english)
    }
}

private extension AlphaCommunityCompose {
    struct ProfileResult: Decodable {
        let exists: Bool
    }

    struct Submission {
        let body: String
        let polishID: String?
        let language: String
        let anonymous: Bool
        let showChildAge: Bool
        let requestID: String
    }

    struct QuestionRequest: Encodable {
        let submission: Submission

        enum CodingKeys: String, CodingKey {
            case body, anonymous
            case originalLanguage = "original_language"
            case source = "version_source"
            case polishID = "polish_id"
            case showChildAge = "show_child_age"
            case clientRequestID = "client_request_id"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(submission.body, forKey: .body)
            try values.encode(submission.language, forKey: .originalLanguage)
            try values.encode(submission.polishID == nil ? "original" : "polished", forKey: .source)
            try values.encodeIfPresent(submission.polishID, forKey: .polishID)
            try values.encode(submission.anonymous, forKey: .anonymous)
            try values.encode(submission.showChildAge, forKey: .showChildAge)
            try values.encode(submission.requestID, forKey: .clientRequestID)
        }
    }

    struct ResponseRequest: Encodable {
        let submission: Submission
        let expectedVersion: Int?

        enum CodingKeys: String, CodingKey {
            case body, language
            case expectedVersion = "expected_version"
            case clientRequestID = "client_request_id"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(submission.body, forKey: .body)
            try values.encode(submission.language, forKey: .language)
            try values.encodeIfPresent(expectedVersion, forKey: .expectedVersion)
            try values.encode(submission.requestID, forKey: .clientRequestID)
        }
    }

    struct PolishRequest: Encodable {
        let text: String
        let language: String
        let aiConsentVersion = "2026-10-01.1"
        let clientRequestID: String

        enum CodingKeys: String, CodingKey {
            case text, language
            case aiConsentVersion = "ai_consent_version"
            case clientRequestID = "client_request_id"
        }
    }

    struct PolishResult: Decodable {
        struct Polish: Decodable {
            let id: String
            let text: String
        }
        let polish: Polish
    }

    struct QuestionResult: Decodable {
        struct Question: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "question_id" }
        }
        struct Delivery: Decodable {
            let recipient_count: Int
            let state: String?
            var verifiedCount: Int? {
                guard recipient_count >= 0,
                      state == nil || state == (recipient_count > 0 ? "delivered" : "no_recipients")
                else { return nil }
                return recipient_count
            }
        }
        let question: Question
        let delivery: Delivery?
    }

    struct ResponseResult: Decodable {
        struct Reply: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id = "reply_id" }
        }
        let reply: Reply
    }
}

@MainActor
struct AlphaCommunityProfileEditor: View {
    let token: String
    let language: String
    let onUnauthorized: () -> Void
    var initialIntents: [String]? = nil
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var profile: Profile?
    @State private var name = ""
    @State private var about = ""
    @State private var city = ""
    @State private var gender: Gender?
    @State private var intents: Set<Intent> = []
    @State private var loaded = false
    @State private var loading = false
    @State private var saving = false
    @State private var conflict = false
    @State private var error: String?

    private let api = AlphaAPI()
    private let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    private let cream = Color(red: 1, green: 250 / 255, blue: 242 / 255)
    private let coral = Color(red: 235 / 255, green: 129 / 255, blue: 131 / 255)
    private let selected = Color(red: 193 / 255, green: 160 / 255, blue: 221 / 255)

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visibleCity: String { city.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedAbout: String { about.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTooLong: Bool {
        guard trimmedName != profile?.displayName else { return false }
        let han = trimmedName.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        return trimmedName.unicodeScalars.count > (han ? 8 : 30)
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        if loading { ProgressView(text("正在读取档案…", "Loading profile…")) }
                        if loaded { editor }
                        if let error {
                            Text(error).font(.footnote).accessibilityAddTraits(.updatesFrequently)
                        }
                        if (!loaded && !loading) || conflict {
                            Button(text("重新加载档案", "Reload profile")) { Task { await load() } }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(.horizontal, 24).padding(.vertical, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cream.opacity(0.84), in: RoundedRectangle(cornerRadius: 28))
                    .padding(12)
                }
                if loaded {
                    Button { Task { await save() } } label: {
                        Text(saving ? text("正在保存…", "Saving…") : text("保存", "Save"))
                            .frame(maxWidth: 212, minHeight: 50)
                            .foregroundStyle(.white)
                            .background(coral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(saving || loading || conflict || trimmedName.isEmpty || nameTooLong || trimmedAbout.unicodeScalars.count > 300 || visibleCity.unicodeScalars.count > 60)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("alpha0-community-profile-save")
                }
            }
            .foregroundStyle(ink)
            .background {
                GeometryReader { geometry in
                    Image("AlphaCommunityHub").resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }.ignoresSafeArea().accessibilityHidden(true)
            }
            .navigationTitle(text("社区档案", "Community profile"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("取消", "Cancel")) { dismiss() }.disabled(saving)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(saving)
        .task { await load() }
    }

    private var editor: some View {
        Group {
            HStack {
                Text(text("我的档案", "My profile"))
                Spacer()
                Text(text("编辑中", "Editing"))
            }
            .font(.footnote).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 20) {
                portrait
                VStack(alignment: .leading, spacing: 4) {
                    TextField(text("你的名字", "Your name"), text: $name)
                        .font(.system(size: 30, weight: .bold)).textContentType(.nickname)
                        .accessibilityLabel(text("社区名字", "Community name"))
                        .accessibilityIdentifier("alpha0-community-profile-name")
                    TextField(text("公开城市（可选）", "Public city (optional)"), text: $city)
                        .textContentType(.addressCity)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if visibleCity.unicodeScalars.count > 60 {
                        Text(text("城市名最多 60 个字符。", "City must be 60 characters or less."))
                            .font(.caption).foregroundStyle(.red)
                    }
                    Text(text("社区名字会同步为你的账号昵称。", "Your community name is also your account name."))
                        .font(.footnote).foregroundStyle(.secondary)
                    if nameTooLong {
                        Text(text("包含中文的名字最多 8 个字，其他名字最多 30 个字符。", "Names containing Chinese characters can have up to 8 characters. Other names can have up to 30."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text(text("我是", "I am")).font(.body.weight(.medium))
                HStack(spacing: 8) {
                    ForEach(Gender.allCases, id: \.self) { option in
                        chip(option.label(language), active: gender == option) { gender = option }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(text("关于我", "About me")).font(.body.weight(.medium))
                ZStack(alignment: .topLeading) {
                    if about.isEmpty {
                        Text(text("写一点关于自己的事", "A little about yourself"))
                            .foregroundStyle(.secondary).padding(12).allowsHitTesting(false)
                    }
                    TextEditor(text: $about).font(.subheadline)
                        .opacity(about.isEmpty ? 0.76 : 1)
                        .padding(4).frame(minHeight: 72, maxHeight: 126)
                        .accessibilityLabel(text("关于我", "About me"))
                        .accessibilityIdentifier("alpha0-community-profile-about")
                        .onChange(of: about) { value in
                            if value.unicodeScalars.count > 300 {
                                about = String(String.UnicodeScalarView(value.unicodeScalars.prefix(300)))
                            }
                        }
                }
                .background(cream, in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(ink.opacity(0.22)) }
            }
            Text(text("希望和新朋友一起", "With new friends, I'd like to…")).font(.body.weight(.medium))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(Intent.displayOrder, id: \.self) { option in
                    chip(option.label(language), active: intents.contains(option)) {
                        if intents.contains(option) { intents.remove(option) }
                        else { intents.insert(option) }
                    }
                }
            }
            Text(text("保存后，其他家长可以看到你的名字、城市和以上内容。请勿填写联系方式或详细住址。",
                      "Other parents can see your name, city and these details after you save. Leave out contact information and exact addresses."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .disabled(saving || loading)
    }

    private var portrait: some View {
        ZStack(alignment: .topLeading) {
            Image("AlphaCommunityProfileBackground").resizable().frame(width: 104, height: 104)
            Image("AlphaCommunityProfileHead").resizable().frame(width: 82.333, height: 71.933)
                .offset(x: 10.4, y: 32.067)
        }
        .frame(width: 104, height: 104)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private func chip(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.subheadline).multilineTextAlignment(.center)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .frame(maxWidth: .infinity, minHeight: 36)
                .foregroundStyle(active ? .white : ink)
                .background(active ? selected : cream, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func load() async {
        guard !loading, !saving else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let reply: ProfileResponse = try await api.get("/community/v1/profiles/me", token: token)
            if reply.exists {
                guard let current = reply.profile, current.version > 0 else { throw AlphaAPIError.invalidResponse }
                profile = current
                name = current.displayName
                about = current.about
                city = current.city
                gender = current.gender
                intents = Set((initialIntents ?? current.intents).compactMap(Intent.init(rawValue:)))
            } else {
                let account: Account = try await api.get("/auth/me", token: token)
                profile = nil
                name = account.nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                about = ""
                // A private account city is not consent to publish a community location.
                city = ""
                gender = nil
                intents = Set((initialIntents ?? []).compactMap(Intent.init(rawValue:)))
            }
            loaded = true
            conflict = false
        } catch is CancellationError {
            return
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch {
            self.error = text("暂时无法读取档案，请重试。", "Could not load your profile. Please retry.")
        }
    }

    private func save() async {
        guard loaded, !loading, !saving, !conflict, !trimmedName.isEmpty, !nameTooLong,
              visibleCity.unicodeScalars.count <= 60, trimmedAbout.unicodeScalars.count <= 300 else { return }
        saving = true
        error = nil
        defer { saving = false }
        do {
            let body = ProfilePatch(
                displayName: profile?.displayName == trimmedName ? nil : trimmedName,
                about: trimmedAbout, city: profile?.city == visibleCity ? nil : visibleCity, gender: gender,
                intents: Intent.allCases.filter(intents.contains), expectedVersion: profile?.version
            )
            try AlphaSession.requireCurrentAccount(token: token)
            let result: ProfileResponse = try await api.send("/community/v1/profiles/me", method: "PATCH", token: token, body: body)
            try AlphaSession.requireCurrentAccount(token: token)
            guard result.exists, let saved = result.profile, saved.version > 0 else { throw AlphaAPIError.invalidResponse }
            let check: ProfileResponse = try await api.get("/community/v1/profiles/me", token: token)
            try AlphaSession.requireCurrentAccount(token: token)
            guard check.exists, let stored = check.profile, stored.version == saved.version,
                  stored.displayName == trimmedName, stored.city == visibleCity,
                  stored.about == body.about, body.gender == nil || stored.gender == body.gender,
                  Set(stored.intents) == Set(body.intents.map(\.rawValue)) else { throw AlphaAPIError.invalidResponse }
            onSaved()
            dismiss()
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch AlphaAPIError.http(409, _) {
            conflict = true
            error = text("档案已在其他设备上更新。请重新加载后继续编辑。", "This profile changed on another device. Reload it before editing again.")
        } catch AlphaAPIError.http(_, "CHINESE_DISPLAY_NAME_TOO_LONG") {
            error = text("包含中文的名字最多 8 个字。", "Names containing Chinese characters can have up to 8 characters.")
        } catch {
            self.error = text("暂时无法确认档案已保存，请重试。", "Could not confirm the profile was saved. Please retry.")
        }
    }

    private func text(_ chinese: String, _ english: String) -> String {
        language.lowercased().hasPrefix("zh") ? chinese : english
    }
}

private extension AlphaCommunityProfileEditor {
    enum Gender: String, Codable, CaseIterable {
        case mom, dad, other

        func label(_ language: String) -> String {
            switch self {
            case .mom: return language.hasPrefix("zh") ? (language == "zh-TW" ? "媽媽" : "妈妈") : "Mom"
            case .dad: return language.hasPrefix("zh") ? "爸爸" : "Dad"
            case .other: return language.hasPrefix("zh") ? "其他" : "Other"
            }
        }
    }

    enum Intent: String, Codable, CaseIterable {
        case ideas = "share_parenting_ideas"
        case talk = "talk_parenting"
        case similar = "similar_experiences"
        case outings = "outings_with_children"
        case nearby = "nearby_parents"
        case casual = "casual_chat"

        static let displayOrder: [Self] = [.talk, .nearby, .casual, .ideas, .similar, .outings]

        func label(_ language: String) -> String {
            let labels: (String, String, String)
            switch self {
            case .ideas: labels = ("交流育儿智慧", "交流育兒智慧", "Parenting ideas")
            case .talk: labels = ("聊聊育儿心事", "聊聊育兒心事", "Parenting chats")
            case .similar: labels = ("经历相似", "經歷相似", "Similar lives")
            case .outings: labels = ("一起遛娃", "一起遛娃", "Outings")
            case .nearby: labels = ("在我附近", "在我附近", "Nearby")
            case .casual: labels = ("随便聊聊", "隨便聊聊", "Just chat")
            }
            return language == "zh-TW" ? labels.1 : language.hasPrefix("zh") ? labels.0 : labels.2
        }
    }

    struct Account: Decodable {
        let nickname: String?
    }

    struct Profile: Decodable {
        let displayName: String
        let about: String
        let city: String
        let gender: Gender?
        let intents: [String]
        let version: Int

        enum CodingKeys: String, CodingKey {
            case displayName = "display_name", gender = "gender_tag"
            case about, city, intents, version
        }
    }

    struct ProfileResponse: Decodable {
        let exists: Bool
        let profile: Profile?
    }

    struct ProfilePatch: Encodable {
        let displayName: String?
        let about: String
        let city: String?
        let gender: Gender?
        let intents: [Intent]
        let expectedVersion: Int?

        enum CodingKeys: String, CodingKey {
            case displayName = "display_name", gender = "gender_tag", expectedVersion = "expected_version"
            case about, city, intents
        }
    }
}
