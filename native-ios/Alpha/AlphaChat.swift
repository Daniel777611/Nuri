import AVFoundation
import AVKit
import CoreText
import CryptoKit
import Foundation
import ImageIO
import PhotosUI
import Security
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// A paused or interrupted AVAudioPlayer also reports isPlaying == false.
// Only a successful delegate callback may advance to another reply segment.
// Each clip owns its own delegate so a late callback cannot complete a newer clip.
@MainActor
final class AlphaVoiceClip: NSObject, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    private var completion: CheckedContinuation<Void, Error>?
    private var used = false

    init(data: Data) throws {
        player = try AVAudioPlayer(data: data)
        super.init()
    }

    func play(started: () -> Void = {}) async throws {
        try Task.checkCancellation()
        guard !used else { throw CancellationError() }
        used = true
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                completion = continuation
                player.delegate = self
                guard player.play(), player.isPlaying else {
                    finish(.failure(AlphaAPIError.invalidResponse))
                    return
                }
                started()
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.stop() }
        })
        try Task.checkCancellation()
    }

    func stop() {
        used = true
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let pending = completion else { return }
        completion = nil
        player.delegate = nil
        player.stop()
        pending.resume(with: result)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            finish(flag ? .success(()) : .failure(AlphaAPIError.invalidResponse))
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in finish(.failure(AlphaAPIError.invalidResponse)) }
    }
}

struct PushChatEntry: Identifiable {
    let id: String
    let content: PushContentLink?
    var reader: AnyView?
    var onEditorFocus: ((Bool) -> Void)?
    var controlsVisible = false
    var onComposerHeight: ((CGFloat) -> Void)?
    var onBranchChange: ((Bool) -> Void)?
    var onContinueAvailable: ((Bool) -> Void)?
    var resumeRequest = 0
    var onShowSources: (() -> Void)?
    var sourceCount = 0
    var sourceURL: URL?
    var sourceThumbnail: URL?
    var showReader: Bool { reader != nil }
}

@MainActor
struct AlphaChat: View {
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: AlphaChatModel

    private let userID: String
    private let push: PushChatEntry?
    @State private var openedBranch: PushChatEntry?
    @State private var showingOrigin = false
    @State private var restoredSources: RestoredBranchSources?
    @State private var visibleSources: RestoredBranchSources?
    @State private var chatting = false
    @State private var pushComposerHeight: CGFloat = 64
    @State private var pushFeedback: AlphaChatMessage?
    @State private var replyReasons = [String: Set<Int>]()
    @State private var pendingReplyDislikes = [String: Bool]()
    @State private var followingBranchEnd = true
    @State private var branchMemory = ScrollMemory()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var connecting = false
    @State private var openingTask: Task<Void, Never>?
    private let token: String
    private let onUnauthorized: () -> Void
    private let aiAllowed: Bool
    private let onBack: (() -> Void)?
    private let onRequestAI: (() -> Void)?

    @StateObject private var composerText: AlphaComposerText
    private var draft: String {
        get { composerText.text }
        nonmutating set { composerText.text = newValue }
    }
    @State private var sendTask: Task<Void, Never>?
    @State private var sendOwner: UUID?
    @State private var selectedPhotoMessage: AlphaChatMessage?
    @State private var historyScroll: String?
    @State private var showLoadingIndicator = false
    @State private var actionMessageID: String?
    @State private var reportMessage: AlphaChatMessage?
    @State private var copiedReply = false
    @State private var readingReplyID: String?
    @State private var replyPlayer: AlphaVoiceClip?
    @State private var replyTask: Task<Void, Never>?
    @State private var mediaError: String?
    @State private var selectingAttachments = false
    @State private var attachmentAnchor = CGRect.zero
    @State private var attachmentSource: AlphaChatAttachmentSource?
    @State private var attachments: [AlphaChatAttachment] = []
    @State private var attachmentPreview: AlphaChatAttachment?
    @State private var attachmentWork: UUID?
    @State private var expandedEditor = false
    @State private var presentingLiveVoice = false
    @State private var recording: AVAudioRecorder?
    @State private var recordingSeconds = 0
    @State private var recordingTask: Task<Void, Never>?
    @State private var recordingRequest: UUID?
    @State private var transcribeTask: Task<Void, Never>?
    @State private var transcribeID: UUID?
    @FocusState private var editorFocused: Bool
    @FocusState private var expandedEditorFocused: Bool
    @ScaledMetric(relativeTo: .body) private var composerFontSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var composerLineHeight: CGFloat = 24

    init(userID: String, token: String, push: PushChatEntry? = nil, notificationSessionID: String? = nil,
         checkinID: String? = nil, cache: AlphaMainChatCache? = nil, onUnauthorized: @escaping () -> Void,
         aiAllowed: Bool = true, onBack: (() -> Void)? = nil, onRequestAI: (() -> Void)? = nil) {
        self.userID = userID
        self.push = push
        // Only the main tab receives the signed-in workspace's text. Article
        // branches and notification sessions always get their own local editor.
        _composerText = StateObject(wrappedValue:
            (push == nil && notificationSessionID == nil ? cache?.unsentText : nil) ?? AlphaComposerText())
        _model = StateObject(wrappedValue: AlphaChatModel(userID: userID, token: token, pushID: push?.id, pushContent: push?.content, notificationSessionID: notificationSessionID,
                                                         checkinID: checkinID, cache: cache, onUnauthorized: onUnauthorized))
        self.token = token
        self.onUnauthorized = onUnauthorized
        self.aiAllowed = aiAllowed
        self.onBack = onBack
        self.onRequestAI = onRequestAI
    }

    var body: some View {
        GeometryReader { chat in
            VStack(spacing: 0) {
                if let push {
                    pushWorkspace(push, width: chat.size.width)
                } else {
                    VStack(spacing: 0) {
                        if let onBack { header(onBack) }
                        if !aiAllowed { consentNotice }
                        transcript(width: chat.size.width)
                    }
                    .frame(height: mainTextExpanded ? 0 : nil)
                    .clipped()
                    .accessibilityHidden(mainTextExpanded)
                    .allowsHitTesting(!mainTextExpanded)
                    // Start opening before the first TextEditor/font layout. Local typing
                    // can overlap the request, but sending still needs a verified session.
                    if model.sessionID != nil || (push == nil && aiAllowed && (model.loading || model.error != nil)) {
                        let showDone = editorFocused && (!expandedEditor || mainTextExpanded)
                        composer(width: chat.size.width, height: max(0, chat.size.height - (showDone ? doneHeight : 0)),
                                 safeBottom: chat.safeAreaInsets.bottom)
                        if showDone { keyboardDone }
                    }
                }
            }
            .accessibilityHidden((expandedEditor && !mainTextExpanded) || selectingAttachments || attachmentPreview != nil || presentingLiveVoice)
            .onPreferenceChange(AlphaChatAttachAnchor.self) { attachmentAnchor = $0 }
            .overlay {
                if expandedEditor && !mainTextExpanded {
                    VStack(spacing: 0) {
                        fullComposer
                        if expandedEditorFocused { keyboardDone }
                    }
                }
            }
            .overlay {
                if selectingAttachments { attachmentMenu(width: chat.size.width) }
            }
            .overlay {
                if let attachmentPreview {
                    AlphaChatAttachmentPreview(attachment: attachmentPreview, language: chatLanguage) { self.attachmentPreview = nil }
                }
            }
#if !NURI_PUBLIC
            .overlay {
                if push == nil, let sessionID = model.sessionID {
                    AlphaRealtimeVoicePanel(token: token, sessionID: sessionID, presented: presentingLiveVoice,
                                            allowed: aiAllowed, locale: chatLanguage,
                                            onClose: { presentingLiveVoice = false },
                                            onTranscriptSaved: model.mergeSavedVoice,
                                            onUnauthorized: onUnauthorized)
                        .id(sessionID + ":" + userID)
                        .allowsHitTesting(presentingLiveVoice)
                }
            }
#endif
            .coordinateSpace(name: "alpha0-chat")
        }
        .background { if push != nil { ForYouBackdrop(asset: "PushUnifiedBackdrop") } else { backdrop } }
        .navigationBarHidden(onBack != nil || push != nil)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                if onBack == nil && push == nil {
                    HStack(spacing: 8) {
                        avatar(size: 34)
                        Text("Nuri").font(.system(size: 18, weight: .medium))
                    }.foregroundStyle(ChatStyle.ink)
                }
            }
        }
        .task { if push?.reader == nil { await model.open(aiAllowed: aiAllowed) } }
#if !NURI_PUBLIC
        .task(id: aiAllowed && scenePhase == .active && model.hasRemoteProductImages) {
            await model.refreshProductImages(aiAllowed: aiAllowed && scenePhase == .active)
        }
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in
            // A new config may invalidate the last voice while this tap is
            // still authorizing. Pending requests are cancelled by the gate.
            if replyPlayer != nil { stopReading() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceAudioInterrupted)) { _ in
            stopReading()
        }
        .onChange(of: token) { _ in stopReading() }
#endif
        .onChange(of: model.sessionID) { id in
            if readingReplyID != nil { stopReading() }
            if let id { composerText.bind(to: id) }
        }
        .fullScreenCover(item: $openedBranch) { target in
            AlphaChat(userID: userID, token: token, push: target, onUnauthorized: onUnauthorized,
                      aiAllowed: aiAllowed, onBack: { openedBranch = nil })
                .environment(\.locale, locale)
        }
        .fullScreenCover(isPresented: $showingOrigin) {
            if let origin = model.origin {
                PushOriginArticle(link: origin, userID: userID, token: token, aiAllowed: aiAllowed,
                                  locale: chatLanguage, onExit: { showingOrigin = false }, onUnauthorized: onUnauthorized)
            }
        }
        .onChange(of: aiAllowed) { allowed in
            if allowed { if push?.reader == nil { Task { await model.open(aiAllowed: true) } } }
            else {
                openingTask?.cancel()
                sendTask?.cancel()
                stopReading()
                cancelRecording()
                selectingAttachments = false
                attachmentSource = nil
                attachmentPreview = nil
                attachmentWork = nil
                expandedEditor = false
                presentingLiveVoice = false
                attachments.removeAll()
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { stopReading() }
            if phase == .background { cancelRecording() }
        }
        .onChange(of: editorFocused) { focused in push?.onEditorFocus?(focused) }
        .onDisappear {
            stopReading()
            if showingOrigin || openedBranch != nil { return }
            openingTask?.cancel()
            sendTask?.cancel()
#if !NURI_PUBLIC
            model.endProductImages()
#endif
            cancelRecording()
            selectingAttachments = false
            attachmentPreview = nil
            attachmentWork = nil
            presentingLiveVoice = false
        }
        .sheet(item: $selectedPhotoMessage) { message in
            AlphaChatPhotos(message: message, model: model)
        }
        .sheet(item: $reportMessage) { message in
            AlphaChatReport { reason, note in
                try await model.report(message, reason: reason, note: note)
            }
        }
        .sheet(item: $attachmentSource) { source in
            let work = attachmentWork
            AlphaChatAttachmentPicker(source: source, limit: 10 - attachments.count) { result in
                guard aiAllowed, work != nil, attachmentWork == work else { return }
                attachmentWork = nil
                let capacity = 10 - attachments.count
                switch result {
                case .success(let media):
                    attachments += media.prefix(capacity)
                case .failure(let error):
                    mediaError = error.text(language: chatLanguage)
                }
            }
            .ignoresSafeArea()
            .interactiveDismissDisabled()
        }
    }

    private var voiceBusy: Bool { recording != nil || recordingRequest != nil || transcribeID != nil }

    private var branchPresented: Bool { push != nil && (push?.reader == nil || chatting) }
    private var branchCanScroll: Bool {
        branchPresented && !showingOrigin && visibleSources == nil && pushFeedback == nil
    }

    // The reader and its scroll view remain mounted below the branch. There is
    // exactly one editor, including while picking a photo, dictating or sending.
    private func pushWorkspace(_ entry: PushChatEntry, width: CGFloat) -> some View {
        let visible = branchPresented || entry.controlsVisible || editorFocused || voiceBusy
            || model.pending != nil || connecting || selectingAttachments || attachmentWork != nil
            || !draft.isEmpty || !attachments.isEmpty || mediaError != nil || model.error != nil
        return ZStack(alignment: .bottom) {
            if let reader = entry.reader {
                reader.opacity(chatting ? 0 : 1).allowsHitTesting(!chatting).accessibilityHidden(chatting)
            }
            if branchPresented || model.sessionID != nil {
                VStack(spacing: 16) {
                    branchHeader
                    transcript(width: width)
                }
                .padding(.bottom, aiAllowed && model.sessionID != nil ? pushComposerHeight : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(ForYouBackdrop(asset: "PushUnifiedBackdrop"))
                .opacity(branchPresented ? 1 : 0)
                .allowsHitTesting(branchPresented)
                .accessibilityHidden(!branchPresented)
            }
            if aiAllowed && (entry.showReader || model.sessionID != nil) {
                pushComposer(width: width)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: PushDockHeight.self, value: geometry.size.height)
                        }
                    }
                    .onPreferenceChange(PushDockHeight.self) { height in
                        guard height > 0 else { return }
                        pushComposerHeight = height
                        entry.onComposerHeight?(height)
                    }
                    .opacity(visible ? 1 : 0)
                    .offset(y: visible ? 0 : pushComposerHeight)
                    .allowsHitTesting(visible).accessibilityHidden(!visible)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: visible)
            }
            if copiedReply {
                CopyNotice(label: t("Copied", "已复制", "已複製")).padding(.bottom, max(100, pushComposerHeight + 12))
                    .task {
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copiedReply = false
                    }
            }
        }
        .foregroundColor(NuriTheme.ink).tint(NuriTheme.accent)
        .onChange(of: entry.resumeRequest) { _ in
            guard model.sessionID != nil, entry.showReader else { return }
            editorFocused = false
            chatting = true
        }
        .onChange(of: chatting) { active in
            entry.onBranchChange?(active)
            if !active { stopReading() }
        }
        .onChange(of: !model.messages.isEmpty || model.pending != nil) { available in
            entry.onContinueAvailable?(available)
        }
        .onChange(of: model.sessionID) { _ in
            pushFeedback = nil
            pendingReplyDislikes.removeAll()
            replyReasons.removeAll()
        }
        .task(id: model.origin?.key) {
            restoredSources = nil
            visibleSources = nil
            guard entry.reader == nil, let link = model.origin else { return }
            do {
                let result = try await RestoredBranchSources.load(link, token: token, locale: chatLanguage)
                guard !Task.isCancelled, link.key == model.origin?.key else { return }
                restoredSources = result
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled { onUnauthorized() }
            } catch { /* Reading the branch remains available if the original has expired. */ }
        }
        .sheet(item: $visibleSources) { selected in
            selected.sheet { visibleSources = nil }
        }
        .sheet(item: $pushFeedback) { item in
            pushFeedbackSheet(item)
        }
        .accessibilityAction(.escape) {
            if branchPresented { leaveBranch() }
        }
    }

    private func leaveBranch() {
        editorFocused = false
        stopReading()
        cancelRecording()
        if push?.reader != nil { chatting = false } else { onBack?() }
    }

    private var branchHeader: some View {
        VStack(spacing: 16) {
            PushNavigationRow(title: t("Push", "推送"), label: t("Back", "返回"),
                              identifier: "push-branch-back", action: leaveBranch)
            if model.origin != nil {
                Button {
                    if push?.reader != nil { leaveBranch() }
                    else {
                        stopReading()
                        cancelRecording()
                        editorFocused = false
                        showingOrigin = true
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text((model.branchTitle ?? "Nuri").replacingOccurrences(of: "\n", with: ""))
                            .lineLimit(2).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(t("Article", "原文")).foregroundColor(NuriTheme.accent).fixedSize()
                    }
                    .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                    .padding(.horizontal, 16).frame(minHeight: 56)
                    .background(ChatStyle.cream, in: RoundedRectangle(cornerRadius: 18))
                    .shadow(color: NuriTheme.ink.opacity(0.06), radius: 8, y: 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(StableButtonStyle()).padding(.horizontal, 24).accessibilityIdentifier("returnArticle")
            }
            if !aiAllowed { consentNotice }
        }
    }

    private func pushComposer(width: CGFloat) -> some View {
        let pending = model.pending
        let expanded = !draft.isEmpty || !attachments.isEmpty || pending != nil || connecting || voiceBusy
        let line = ceil(composerLineHeight)
        let lines = measuredDraftLines(width: max(40, width - 80), lineLimit: 5)
        return VStack(alignment: .leading, spacing: 4) {
            if let error = mediaError ?? model.error {
                HStack {
                    Text(error).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                    if mediaError != nil {
                        CompactAction(icon: "xmark", label: t("Dismiss", "关闭", "關閉")) { mediaError = nil }
                    }
                }
            }
            if attachmentWork != nil, attachmentSource == nil { ProgressView() }
            if !AlphaChatDraft.validQuestion(draft), pending == nil {
                Text(t("Shorten your question to 6,000 characters.", "请将追问缩短至 6000 字以内。", "請將追問縮短至 6000 字以內。"))
                    .font(.footnote).foregroundColor(NuriTheme.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                if pending?.imageBase64 != nil || (!attachments.isEmpty && pending == nil) {
                    pushPhotoStrip(pending)
                }
                textInput(expanded: false)
                    .frame(height: max(40, CGFloat(lines) * line + 16))
                    .padding(.horizontal, expanded ? 16 : 48)
                    .padding(.top, expanded ? 4 : 2)
                    .padding(.bottom, expanded ? 46 : 2)
                    .opacity(pending == nil ? 1 : 0).accessibilityHidden(pending != nil)
                    .overlay(alignment: .topLeading) {
                        if let pending {
                            Text(pending.text.isEmpty ? t("Photo", "图片", "圖片") : pending.text)
                                .font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing)
                                .foregroundColor(NuriTheme.secondary).lineLimit(5)
                                .padding(.horizontal, 16).padding(.top, 12)
                                .accessibilityLabel(t("Submitted question", "正在回复的问题", "正在回覆的問題") + " " + pending.text)
                        }
                    }
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .overlay(alignment: .bottom) { pushComposerActions.padding(.horizontal, 4).padding(.bottom, 2) }
            .buttonStyle(StableButtonStyle())
            .background(.white, in: RoundedRectangle(cornerRadius: 24))
            .shadow(color: .black.opacity(0.08), radius: 4)
            // This composer can be presented outside a navigation toolbar.
            // Keep Done in the focus-dependent footer, clear of the send button.
            if editorFocused {
                HStack {
                    Spacer()
                    Button(t("Done", "完成")) { editorFocused = false }
                        .font(.body.weight(.medium))
                        .foregroundColor(ChatStyle.coral)
                        .padding(.horizontal, 16).frame(minHeight: NuriMetrics.hitSize)
                        .background(.thinMaterial, in: Capsule())
                        .buttonStyle(StableButtonStyle())
                        .accessibilityIdentifier("push-composer-input-keyboard-done")
                }.padding(.trailing, -8)
            }
        }
        .padding(.horizontal, 24).padding(.top, branchPresented ? 8 : 0).padding(.bottom, editorFocused ? 0 : 8)
        .background(BottomFade()).accessibilityIdentifier("push-branch-composer")
    }

    private func pushPhotoStrip(_ pending: AlphaChatDraft?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if let pending {
                    ForEach(Array(pending.photos.enumerated()), id: \.offset) { _, data in
                        if let attachment = AlphaChatAttachment(restoring: data) {
                            pushThumb(attachment)
                        }
                    }
                } else {
                    ForEach(attachments) { attachment in
                        HStack(spacing: 8) {
                            Button {
                                editorFocused = false
                                stopReading()
                                attachmentPreview = attachment
                            } label: { pushThumb(attachment) }
                            .accessibilityLabel(t("Preview attachment", "预览附件", "預覽附件"))
                            CompactAction(icon: "xmark.circle.fill", label: t("Remove attachment", "移除附件")) {
                                attachments.removeAll { $0.id == attachment.id }
                                mediaError = nil
                            }
                        }.disabled(composerBlocked)
                    }
                }
            }
        }
        .frame(height: 56).padding(.horizontal, 16).padding(.top, 12)
    }

    private func pushThumb(_ attachment: AlphaChatAttachment) -> some View {
        ZStack {
            if let bytes = attachment.thumbnail, let image = UIImage(data: bytes) {
                Image(uiImage: image).resizable().scaledToFill().frame(width: 56, height: 56)
            }
            if attachment.video != nil { NuriIcon(name: "play.circle.fill") }
        }.frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var pushComposerActions: some View {
        HStack(spacing: 0) {
            attachmentButton(iconSize: 20, enclosingCircle: false, measured: true)
            if let recording {
                DictationWaveform(recorder: recording)
                    .padding(.horizontal, 8)
            } else {
                Spacer(minLength: 0)
            }
            if connecting || model.stopping || transcribeID != nil || recordingRequest != nil {
                ProgressView().frame(width: 44, height: 44)
            } else if let pending = model.pending, !model.isSending, sendTask == nil {
                Button(pending.reuse_image == true ? t("Back to history", "返回记录", "返回紀錄") : t("Edit", "编辑", "編輯")) {
                    editFailedQuestion(pending)
                }.frame(minWidth: 52, minHeight: 44)
                Button(t("Retry", "重试", "重試")) { deliver() }.frame(minWidth: 52, minHeight: 44)
            } else {
                Button {
                    if recording != nil { endRecording(send: false) }
                    else { editorFocused = false; startRecording() }
                } label: {
                    NuriIcon(name: recording == nil ? "mic" : "stop.circle", size: 20)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(model.pending != nil || attachmentWork != nil)
                .opacity(model.pending != nil ? 0.45 : 1)
                .accessibilityLabel(recording == nil ? t("Dictate", "语音输入", "語音輸入") : t("Stop dictation", "结束语音输入", "結束語音輸入"))
                .accessibilityIdentifier("voice")
                if model.isSending {
#if NURI_PUBLIC
                    ProgressView().frame(width: 44, height: 44)
#else
                    Button(t("Stop", "停止")) { model.stop(); sendTask?.cancel() }
                        .font(NuriTheme.font(16, bold: true)).foregroundColor(NuriTheme.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("stop")
#endif
                } else if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty {
                    Button { startNewMessage(draft) } label: {
                        NuriIcon(name: "arrow.up", size: 20, tint: .white)
                            .frame(width: 28, height: 28)
                            .background(NuriTheme.accent, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(t("Send", "发送", "傳送"))
                    .accessibilityIdentifier("push-composer-send")
                    .disabled(!canSend || !AlphaChatDraft.validQuestion(draft))
                    .opacity(voiceBusy ? 0.45 : 1)
                }
            }
        }
    }

    private var backdrop: some View {
        GeometryReader { geometry in
            Image("AlphaChatBackground")
                .resizable().scaledToFill()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .blur(radius: 20 * geometry.size.width / 402)
                .overlay(.white.opacity(0.5))
                .clipped()
        }
        .ignoresSafeArea(.all, edges: .all)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func header(_ back: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: { editorFocused = false; back() }) {
                Image(systemName: "chevron.left").font(.system(size: 17))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t("Back", "返回")).accessibilityIdentifier("main-chat-back")
            avatar(size: 34)
            Text("Nuri").font(.system(size: 18, weight: .medium))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .foregroundStyle(ChatStyle.ink)
        .frame(height: 60)
        .padding(.leading, 12)
        .padding(.trailing, 24)
    }

    @ViewBuilder
    private var consentNotice: some View {
        let label = t("AI is off. You can still read earlier conversations.", "AI 当前已关闭，仍可查看以前的对话。")
        if let onRequestAI {
            Button(action: onRequestAI) { Text(label).frame(maxWidth: .infinity, minHeight: 44) }
                .buttonStyle(.plain)
        } else {
            Text(label).padding(12).frame(maxWidth: .infinity)
        }
    }

    private func avatar(size: CGFloat) -> some View {
        Color(red: 0.96, green: 0.93, blue: 0.87).opacity(0.12)
            .frame(width: size, height: size)
            .overlay(alignment: .topLeading) {
                Image("AlphaChatAvatar")
                    .resizable()
                    .frame(width: 84.24 * size / 34, height: 112.66 * size / 34)
                    .offset(x: -12.42 * size / 34, y: -3.43 * size / 34)
            }
            .clipShape(Circle())
            .accessibilityHidden(true)
    }

    private var visibleRemoteTurn: String? {
        guard branchPresented, !showingOrigin, scenePhase == .active else { return nil }
        return model.remoteBranchTurn
    }

    private func transcript(width: CGFloat) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: push == nil ? 16 : 24) {
                    if model.loading && model.messages.isEmpty && (push != nil || showLoadingIndicator) {
                        ProgressView().padding(.vertical, 24)
                            .accessibilityLabel(t("Loading conversation", "正在加载对话…"))
                    }
                    if model.sessionID == nil, let error = model.error {
                        Button { Task { await model.open(aiAllowed: aiAllowed) } } label: {
                            VStack(spacing: 4) {
                                Text(t("Couldn’t open this conversation. Tap to retry.", "对话未能打开，点此重试"))
                                Text(error).font(.footnote).foregroundStyle(ChatStyle.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                    if model.olderCursor != nil {
                        Button(t("Load earlier messages", "加载更早的消息")) {
                            let first = model.messages.first?.id
                            Task {
                                await model.loadOlder()
                                historyScroll = first
                            }
                        }
                        .disabled(model.loadingOlder)
                        .frame(minHeight: 44)
                    }
                    ForEach(model.rows) { row in
                        switch row {
                        case .message(let message):
                            chatMessage(message, width: width).id(message.id)
                                .disabled(model.sessionID == nil)
                        case .retry(let turn):
                            if aiAllowed { retryBubble(turn) }
                        }
                    }
                    if push != nil, let pending = model.pending, aiAllowed {
                        branchPending(pending)
                    } else if let pending = model.pending, aiAllowed {
                        bubble(user: true) {
                            let photos = pending.photos
                            if !photos.isEmpty { photoTiles(photos.map(Optional.some)) }
                            if !pending.text.isEmpty { messageText(pending.text, rich: false) }
#if NURI_PUBLIC
                            if !model.isSending {
                                Button(t("Retry this message", "重试这条消息")) { deliver() }
                                    .font(.footnote.weight(.medium))
                            }
#endif
                        }
                        if model.isSending {
                            if model.partial.isEmpty {
                                bubble(user: false, fill: false) {
                                    Text(t("Nuri is thinking…", "Nuri正在思考中…"))
                                        .font(.system(size: 14)).foregroundStyle(ChatStyle.secondary)
                                        .frame(minHeight: 24)
                                }
                            } else {
                                bubble(user: false) { messageText(model.partial, rich: true) }
                            }
                        }
                    }
                    Color.clear.frame(height: push == nil ? 1 : 12).id("chat-bottom")
                }
                .padding(.horizontal, 24)
                .padding(.top, push == nil ? 8 : 4)
                .padding(.bottom, push == nil ? 16 : 0)
                .background {
                    if push != nil {
                        ScrollActivityProbe(memory: branchMemory) { movement in
                            if branchCanScroll && movement.scrolling { followingBranchEnd = movement.atEnd || branchMemory.atEnd }
                        }
                    }
                }
            }
            .modifier(PushTranscriptKeyboard(enabled: push != nil))
            .background {
                if push == nil {
                    GeometryReader { viewport in
                        Color.clear.preference(key: MainChatViewportHeight.self, value: viewport.size.height)
                    }
                }
            }
            .onPreferenceChange(MainChatViewportHeight.self) { height in
                guard push == nil, height > 0, editorFocused, !mainTextExpanded else { return }
                scroll.scrollTo("chat-bottom", anchor: .bottom)
            }
            .onChange(of: branchCanScroll) { active in
                if push != nil {
                    branchMemory.setSuspended(!active)
                    if active && followingBranchEnd { branchMemory.jump(toEnd: true) }
                }
            }
            .onChange(of: pushComposerHeight) { _ in
                if branchCanScroll && followingBranchEnd { branchMemory.jump(toEnd: true) }
            }
            .onChange(of: editorFocused) { _ in
                if branchCanScroll && followingBranchEnd { branchMemory.jump(toEnd: true) }
            }
            .task(id: model.loading && model.messages.isEmpty) {
                showLoadingIndicator = false
                guard push == nil, model.loading, model.messages.isEmpty else { return }
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                if !Task.isCancelled { showLoadingIndicator = true }
            }
            .task(id: visibleRemoteTurn) { [turn = visibleRemoteTurn] in
                if let turn { await model.followRemoteTurn(turn) }
            }
            .task(id: model.deliveryID) { [attempt = model.deliveryID] in
                if let attempt, await model.stalled(attempt), !Task.isCancelled, model.deliveryID == attempt {
                    interruptReply(timedOut: true)
                }
            }
            .task(id: aiAllowed ? model.recoveryKey : nil) {
                if aiAllowed, let key = model.recoveryKey { await model.recoverAnswer(key) }
            }
            .refreshable { await model.refresh() }
            .onChange(of: [model.sessionID, model.latestID]) { _ in
                if push == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
                else if branchCanScroll && followingBranchEnd { branchMemory.jump(toEnd: true) }
            }
            .onChange(of: model.partial) { value in
                guard !value.isEmpty else { return }
                if push == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
                else if branchCanScroll && followingBranchEnd { branchMemory.jump(toEnd: true) }
            }
            .onChange(of: model.isSending) { sending in
                guard sending else { return }
                if push == nil { scroll.scrollTo("chat-bottom", anchor: .bottom) }
                else {
                    followingBranchEnd = true
                    branchMemory.jump(toEnd: true)
                }
            }
            .onChange(of: historyScroll) { id in
                if let id { scroll.scrollTo(id, anchor: .top) }
                historyScroll = nil
            }
        }
    }

    @ViewBuilder
    private func chatMessage(_ message: AlphaChatMessage, width: CGFloat) -> some View {
#if !NURI_PUBLIC
        let products = push == nil && message.role == "ai" ? message.comparison : nil
        let displaysProducts = products != nil
#else
        let displaysProducts = false
#endif
        if message.isSupportedBranch, push == nil,
           let branchID = message.transition?.branch_id, UUID(uuidString: branchID) != nil {
            Button {
                editorFocused = false
                stopReading()
                openedBranch = PushChatEntry(id: branchID, content: nil)
            } label: {
                HStack(spacing: 8) {
                    Text((message.transition?.title ?? t("Recommendation", "推送")).replacingOccurrences(of: "\n", with: ""))
                        .foregroundColor(NuriTheme.ink).lineLimit(2).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(t("Original conversation", "原对话", "原對話")).foregroundColor(NuriTheme.accent).fixedSize()
                }
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .frame(minHeight: 56)
                .background(ChatStyle.cream, in: RoundedRectangle(cornerRadius: 18))
                .contentShape(Rectangle())
            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("push-branch-card")
        } else if push != nil {
            branchMessage(message)
        } else if message.transition?.kind == "memory_context", let transition = message.transition {
            VStack(alignment: .leading, spacing: 8) {
                Label(t("Recovered family memories", "已恢复的家庭记忆"), systemImage: "sparkles")
                    .font(.system(size: 14, weight: .medium))
                if let notice = transition.notice {
                    Text(notice).font(.footnote).foregroundStyle(ChatStyle.secondary)
                }
                ForEach(Array((transition.items ?? []).enumerated()), id: \.offset) { _, item in
                    Text(item.text).font(.system(size: 15))
                }
            }
            .foregroundStyle(ChatStyle.ink)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ChatStyle.cream.opacity(0.8), in: RoundedRectangle(cornerRadius: 18))
        } else if message.transition?.kind == "card_opened", message.text?.isEmpty != false {
            HStack(spacing: 8) {
                Rectangle().fill(ChatStyle.accent.opacity(0.2)).frame(height: 1)
                Label(message.transition?.label ?? t("Learning capsule", "学习胶囊"), systemImage: "bookmark")
                    .font(.system(size: 13)).lineLimit(1)
                    .foregroundStyle(ChatStyle.accent)
                    .fixedSize(horizontal: true, vertical: false)
                Rectangle().fill(ChatStyle.accent.opacity(0.2)).frame(height: 1)
            }
        } else if message.text?.isEmpty == false || message.hasPhotos || displaysProducts {
            let user = message.role == "user"
            let allowActions = !user && message.transition?.kind != "card_opened"
                && UUID(uuidString: message.id) != nil
            let onAvatar: (() -> Void)? = allowActions ? { toggleActions(for: message.id) } : nil
#if !NURI_PUBLIC
            let hasCards = products?.offers.isEmpty == false
            let prose = products?.replyText(message.text) ?? message.text
#else
            let hasCards = false
            let prose = message.text
#endif
            let showBubble = !hasCards || message.hasPhotos || prose?.isEmpty == false
            VStack(alignment: .leading, spacing: 0) {
                if showBubble {
                    bubble(user: user, onAvatar: onAvatar) {
                        if message.hasPhotos {
                            ChatPhotoThumbnails(message: message, model: model) {
                                stopReading()
                                selectedPhotoMessage = message
                            }
                        }
                        if let text = prose, !text.isEmpty, !(message.hasPhotos && text == "[图片]") {
                            messageText(text, rich: !user, settled: push == nil && !user)
                        }
#if !NURI_PUBLIC
                        if let products, !hasCards, prose?.isEmpty != false {
                            Text(products.status == "unavailable"
                                 ? t("Product search is temporarily unavailable.", "商品查询暂时不可用。", "商品查詢暫時不可用。")
                                 : t("No matching products found.", "未找到匹配的商品。", "未找到符合的商品。"))
                        }
#endif
                        if !hasCards, let title = message.transition?.label, !title.isEmpty {
                            Text(title).font(.system(size: 14, weight: .medium))
                        }
                        if allowActions && !hasCards { chatActions(message) }
                    }
                }
#if !NURI_PUBLIC
                if let products, hasCards {
                    HStack(alignment: .top, spacing: 0) {
                        if showBubble {
                            Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
                        } else {
                            chatAvatar(onAvatar)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            AlphaProductCards(comparison: products, language: chatLanguage,
                                              allowRemoteThumbnails: aiAllowed && scenePhase == .active && model.remoteProductImagesAllowed,
                                              viewportWidth: width)
                            if allowActions { chatActions(message) }
                        }
                    }
                }
#endif
            }
        }
    }

    @ViewBuilder
    private func chatActions(_ message: AlphaChatMessage) -> some View {
        if actionMessageID == message.id, let text = message.text, !text.isEmpty {
            HStack(spacing: 0) {
                Spacer()
                buttonIcon("doc.on.doc", label: t("Copy reply", "复制回复")) {
                    UIPasteboard.general.string = text
                    copiedReply = true
                }
                buttonIcon(message.reported == true ? "flag.fill" : "flag",
                           label: message.reported == true ? t("Reply reported", "已举报这条回复") : t("Report reply", "举报这条回复")) {
                    reportMessage = message
                }.disabled(message.reported == true)
            }
        }
        HStack(spacing: 0) {
            if aiAllowed, message.text?.isEmpty == false, !voiceBusy {
                buttonIcon(readingReplyID == message.id ? "stop.circle" : "speaker.wave.2",
                           label: readingReplyID == message.id ? t("Stop reading", "停止朗读") : readReplyLabel) {
                    readReply(message)
                }
                if readingReplyID == message.id {
#if NURI_PUBLIC
                    Text(t("On device", "设备朗读", "裝置朗讀")).font(.caption)
                        .foregroundStyle(ChatStyle.secondary).lineLimit(1)
#else
                    Text(t("AI voice", "AI 语音")).font(.caption)
                        .foregroundStyle(ChatStyle.secondary).lineLimit(1)
#endif
                }
            }
            Spacer(minLength: 0)
            ratingButton(.like, message: message)
            ratingButton(.dislike, message: message)
        }
    }

    private func pushAvatar(_ text: String) -> some View {
        Circle().fill(Color(red: 0.85, green: 0.83, blue: 0.85))
            .overlay(Text(text).font(NuriTheme.font(14, bold: true)).foregroundColor(NuriTheme.secondary))
            .frame(width: 40, height: 40).accessibilityHidden(true)
    }

    private func pushQuestion<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Spacer(minLength: 20)
            VStack(alignment: .leading, spacing: 10, content: content)
                .font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color(red: 0.92, green: 0.51, blue: 0.51).opacity(0.15), in: RoundedRectangle(cornerRadius: 18))
            pushAvatar(t("Me", "我"))
        }
    }

    private func pushAnswer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            avatar(size: 40)
            VStack(alignment: .leading, spacing: 12, content: content)
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .background(ChatStyle.cream, in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: .black.opacity(0.04), radius: 4, y: 1)
            Spacer(minLength: 0)
        }
    }

    private var pushThinking: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(t("Preparing a reply…", "正在整理回复…", "正在整理回覆…"))
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
        }
    }

    private func retryBubble(_ turn: AlphaRetryTurn) -> some View {
        bubble(user: true) {
            let photos = turn.draft.photos
            if !photos.isEmpty { photoTiles(photos.map(Optional.some)) }
            if !turn.draft.text.isEmpty { messageText(turn.draft.text, rich: false) }
            HStack(spacing: 18) {
                Button(t("Retry this message", "重试这条消息", "重試這則訊息")) {
                    guard sendTask == nil, !composerBlocked, !voiceBusy, model.retry(turn.id) else { return }
                    stopReading()
                    deliver()
                }
                .accessibilityIdentifier("chat-retry")
                Button(t("Dismiss retry", "取消重试", "取消重試")) { model.dismissRetry(turn) }
                    .foregroundStyle(ChatStyle.secondary)
                    .accessibilityIdentifier("chat-dismiss-retry")
            }
            .font(.footnote.weight(.medium))
            .buttonStyle(.plain)
            .disabled(composerBlocked || voiceBusy || selectingAttachments || sendTask != nil)
        }
    }

    private func branchPending(_ pending: AlphaChatDraft) -> some View {
        VStack(spacing: 24) {
            pushQuestion {
                if !pending.photos.isEmpty { photoTiles(pending.photos.map(Optional.some)) }
                if !pending.text.isEmpty { Text(pending.text) }
            }
            pushAnswer {
                if model.isSending || model.stopping || sendTask != nil {
                    if model.partial.isEmpty { pushThinking }
                    else {
                        Text(ChatMessageText.render(model.partial, rich: true))
                            .font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing)
                    }
                } else { branchRetry(stopped: false, action: deliver) }
            }
        }
    }

    private func branchRetry(stopped: Bool, action: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Text(stopped ? t("Reply stopped", "已停止回复", "已停止回覆")
                 : t("Couldn’t finish this reply", "暂时没能完成回复", "暫時沒能完成回覆"))
                .font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing)
            Spacer(minLength: 0)
            if let action {
                CompactAction(icon: "arrow.clockwise", label: t("Retry", "重试", "重試"), action: action)
                    .disabled(!aiAllowed || model.isSending || model.stopping || sendTask != nil)
                    .accessibilityIdentifier("retry")
            }
        }
    }

    @ViewBuilder
    private func branchMessage(_ item: AlphaChatMessage) -> some View {
        if item.role == "user" {
            VStack(spacing: 24) {
                pushQuestion {
                    if item.hasPhotos {
                        ChatPhotoThumbnails(message: item, model: model) { stopReading(); selectedPhotoMessage = item }
                    }
                    if let text = item.text, !text.isEmpty, !(item.hasPhotos && text == "[图片]") {
                        Text(text).textSelection(.enabled)
                    }
                }
                if item.state == "failed" || item.state == "stopped" {
                    pushAnswer {
                        if item.id == model.latestID && model.pending == nil {
                            branchRetry(stopped: item.state == "stopped") {
                                if model.retryBranch(item, locale: locale) { deliver() }
                            }
                        } else { branchRetry(stopped: item.state == "stopped", action: nil) }
                    }
                } else if item.state == "generating" {
                    pushAnswer { pushThinking }
                }
            }
        } else if let answer = item.text, !answer.isEmpty {
            pushAnswer {
                Text(ChatMessageText.render(answer, rich: true))
                    .font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                let count = restoredSources?.count ?? push?.sourceCount ?? 0
                if count > 0 {
                    HStack(spacing: 6) {
                        Text(t("Article sources", "本篇来源", "本篇來源")).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                        CitationPill(count: count, primary: restoredSources?.firstThumbnail ?? push?.sourceThumbnail,
                                     page: restoredSources?.firstURL ?? push?.sourceURL) {
                            editorFocused = false
                            if let restoredSources { visibleSources = restoredSources }
                            else { push?.onShowSources?() }
                        }
                            .accessibilityLabel(t("View sources", "查看来源", "查看來源"))
                    }
                }
                if UUID(uuidString: item.id) != nil { pushReplyActions(item, text: answer) }
            }.accessibilityIdentifier("reply-\(item.id)")
        }
    }

    private func pushReplyActions(_ item: AlphaChatMessage, text: String) -> some View {
        let selected = item.feedbackRating == .dislike || pendingReplyDislikes[item.id] == true
        let saving = model.savingRatings.contains(item.id) || pendingReplyDislikes[item.id] != nil
        return HStack(spacing: 0) {
            CompactAction(icon: "doc.on.doc", label: t("Copy reply", "复制回复", "複製回覆")) {
                UIPasteboard.general.string = text
                copiedReply = true
            }
#if NURI_PUBLIC
            // The main-chat feedback contract only supports like / dislike.
            CompactAction(icon: selected ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                          label: t("Dislike reply", "不喜欢这条回复", "不喜歡這則回覆")) {
                Task { await model.rate(item, rating: .dislike) }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(saving || selected)
#else
            CompactAction(icon: selected ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                          label: selected ? t("Undo reply feedback", "取消回复反馈", "取消回覆意見")
                              : t("Reply feedback", "反馈回复", "回覆意見")) {
                toggleReplyFeedback(item)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(saving)
#endif
            if aiAllowed && !voiceBusy {
                CompactAction(icon: readingReplyID == item.id ? "stop.circle" : "speaker.wave.2",
                              label: readingReplyID == item.id ? t("Stop reading", "停止朗读", "停止朗讀") : readReplyLabel) {
                    readReply(item)
                }
            }
        }
        .padding(.leading, -14)
        .contextMenu {
            Button { Task { await model.rate(item, rating: .like) } } label: {
                Label(t("Like reply", "喜欢这条回复", "喜歡這條回覆"), systemImage: "hand.thumbsup")
            }
            .disabled(saving || item.feedbackRating == .like)
            Button { reportMessage = item } label: {
                Label(t("Report reply", "举报这条回复", "檢舉這條回覆"), systemImage: "flag")
            }.disabled(item.reported == true)
        }
    }

#if !NURI_PUBLIC
    // The first tap rates the answer. Closing the optional reasons sheet
    // never sends a second request. A second tap clears only this answer.
    private func toggleReplyFeedback(_ item: AlphaChatMessage) {
        guard let session = model.sessionID, item.role == "ai",
              pendingReplyDislikes[item.id] == nil, !model.savingRatings.contains(item.id) else { return }
        editorFocused = false
        let selecting = item.feedbackRating != .dislike
        pendingReplyDislikes[item.id] = selecting
        if selecting { pushFeedback = item }
        Task {
            await model.setBranchDislike(item, session: session, selected: selecting)
            guard model.sessionID == session else { return }
            pendingReplyDislikes[item.id] = nil
            if model.messages.first(where: { $0.id == item.id })?.feedbackRating != .dislike {
                replyReasons[item.id] = nil
                if pushFeedback?.id == item.id { pushFeedback = nil }
            }
        }
    }

#endif
    private func pushFeedbackSheet(_ item: AlphaChatMessage) -> some View {
        let labels = [t("Not interested", "不感兴趣", "不感興趣"), t("Content issue", "内容有问题", "內容有問題"),
                      t("Not relevant", "不符合我的情况", "不符合我的情況")]
        return PushReplyFeedbackForm(title: t("Reply feedback", "反馈这条回复", "回饋這則回覆"),
            done: t("Done", "完成"),
            note: t("Optional reasons stay in this conversation only.", "原因选填，仅在本次对话中保留。", "原因選填，僅在本次對話中保留。"),
            labels: labels, selection: Binding(get: { replyReasons[item.id] ?? [] }, set: { selection in
                guard pushFeedback?.id == item.id else { return }
                replyReasons[item.id] = selection
            }))
    }

    private func toggleActions(for id: String) {
        actionMessageID = actionMessageID == id ? nil : id
    }

    @ViewBuilder
    private func messageText(_ text: String, rich: Bool, settled: Bool = false) -> some View {
        let label = ChatMessageText(text: text, rich: rich)
        if settled { label.equatable() } else { label }
    }

    // Defer Markdown work until SwiftUI actually needs a new body. Compare the
    // full text, not the message ID, because restored messages can change.
    private struct ChatMessageText: View, Equatable {
        let text: String
        let rich: Bool

        var body: some View {
            let attributed = Self.render(text, rich: rich)
            return Text(attributed)
                .font(.system(size: 16))
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }

        static func render(_ text: String, rich: Bool) -> AttributedString {
            var attributed = rich
                ? (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
                : AttributedString(text)
            let unsupported = attributed.runs.compactMap { run -> Range<AttributedString.Index>? in
                guard let link = run.link else { return nil }
                guard link.scheme?.lowercased() == "https", link.host != nil,
                      link.user == nil, link.password == nil else { return run.range }
                return nil
            }
            for range in unsupported { attributed[range].link = nil }
            return attributed
        }
    }

    private func chatAvatar(_ onAvatar: (() -> Void)?) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: 44, height: 44)
            if let onAvatar {
                Button(action: onAvatar) { avatar(size: 36).frame(width: 44, height: 44, alignment: .leading) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("Reply actions", "回复操作"))
            } else {
                avatar(size: 36).padding(.top, 4)
            }
        }
        .padding(.top, 8)
    }

    private func bubble<Content: View>(user: Bool, fill: Bool = true, onAvatar: (() -> Void)? = nil,
                                       @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if user {
                Color.clear.frame(width: 44, height: 1).accessibilityHidden(true)
                Spacer(minLength: 0)
            } else {
                chatAvatar(onAvatar)
            }
            VStack(alignment: .leading, spacing: 4, content: content)
                .padding(.horizontal, 16)
                .padding(.vertical, user ? 12 : 14)
                .frame(maxWidth: !user && fill ? .infinity : nil, alignment: .leading)
                .background(user ? ChatStyle.coral.opacity(0.15) : ChatStyle.cream, in: RoundedRectangle(cornerRadius: 18))
                .foregroundStyle(ChatStyle.ink)
                .shadow(color: .black.opacity(0.10), radius: 4)
            if !user && !fill { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity)
    }

    private func buttonIcon(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 18))
                .foregroundStyle(ChatStyle.ink)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func ratingButton(_ rating: AlphaChatRating, message: AlphaChatMessage) -> some View {
        let selected = message.feedbackRating == rating
        return Button {
            Task { await model.rate(message, rating: rating) }
        } label: {
            Image(rating.imageName)
                .resizable().scaledToFit()
                .frame(width: 20, height: 20)
                .frame(width: 44, height: 44)
                .background(selected ? ChatStyle.accent.opacity(0.12) : .clear, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rating == .like ? t("Like reply", "喜欢这条回复") : t("Dislike reply", "不喜欢这条回复"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(model.savingRatings.contains(message.id))
    }

    // Keep a single TextEditor (including marked IME text and selection) when
    // a text-only main conversation grows from a line into half or full height.
    private var mainTextExpanded: Bool {
        push == nil && expandedEditor && attachments.isEmpty
    }

    // The system resizes the chat for the keyboard. Keep the input and its
    // dismissal control in that same layout, including when the IME changes height.
    private var doneHeight: CGFloat { max(44, ceil(composerLineHeight) + 12) }

    private var keyboardDone: some View {
        Button {
            editorFocused = false
            closeExpandedEditor()
        } label: {
            Text(t("Done", "完成"))
                .font(.body.weight(.semibold))
                .foregroundColor(ChatStyle.coral)
                .frame(minWidth: 44, minHeight: doneHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("alpha-chat-keyboard-done")
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, 24)
    }

    private func composer(width: CGFloat, height: CGFloat, safeBottom: CGFloat) -> some View {
        let bottom: CGFloat = editorFocused ? 0 : (mainTextExpanded ? 12 : (voiceBusy ? max(8, 42 - safeBottom) : max(-8, 27 - safeBottom)))
        let available = height - (onBack == nil ? 0 : 60)
        return VStack(alignment: .leading, spacing: 12) {
            if attachmentWork != nil && attachmentSource == nil {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(t("Preparing media…", "正在准备照片和视频…", "正在準備照片和影片…"))
                }
                .font(.footnote)
                .foregroundStyle(ChatStyle.secondary)
                .padding(12)
            }
            if voiceBusy {
                voiceComposer
                restingVoiceRow
            } else if attachments.isEmpty {
                compactComposer(width: max(0, width - 48), available: available, totalHeight: height)
            } else {
                HStack(alignment: .bottom, spacing: 8) {
                    mediaComposer(available: height)
#if !NURI_PUBLIC
                    realtimeButton
#endif
                }
            }
            if let error = mediaError ?? (model.sessionID == nil ? nil : model.error) {
                HStack {
                    Text(error).font(.footnote)
                    Spacer(minLength: 0)
                    if mediaError != nil {
                        buttonIcon("xmark", label: t("Close", "关闭", "關閉")) { mediaError = nil }
                    }
                }
                .foregroundStyle(ChatStyle.secondary)
            }
        }
        .padding(.horizontal, attachments.isEmpty || voiceBusy ? 24 : 18)
        .padding(.top, mainTextExpanded ? 0 : 12)
        .padding(.bottom, bottom)
        .overlay(alignment: .top) {
            if copiedReply {
                Text(t("Copied", "已复制", "已複製")).font(.footnote)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .offset(y: -35)
                    .task {
                        try? await Task.sleep(nanoseconds: 1_250_000_000)
                        copiedReply = false
                    }
            }
        }
    }

#if !NURI_PUBLIC
    private var realtimeButton: some View {
        composerIcon("AlphaChatRealtimePulse", size: 22,
                     label: t("Live voice", "实时语音", "即時語音"), action: openRealtimeVoice)
            .accessibilityIdentifier("alpha-live-voice-open")
            .disabled(composerBlocked)
            .opacity(composerBlocked ? 0.4 : 1)
    }
#endif

    private var restingVoiceRow: some View {
        HStack(spacing: 16) {
            attachmentButton(iconSize: 20, enclosingCircle: true, measured: false)
            HStack(spacing: 8) {
                Text(draft.isEmpty ? t("Say something to Nuri…", "和 Nuri 说点什么…", "和 Nuri 說點什麼…") : draft)
                    .font(Font(editorFont as CTFont)).foregroundStyle(ChatStyle.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                microphoneButton(compact: true).opacity(0.35)
            }
            .padding(.leading, 20).padding(.trailing, 6)
            .frame(height: 60)
            .background { material(Capsule()) }
        }
        .disabled(true)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func needsHalfEditor(width: CGFloat) -> Bool {
        guard !draft.isEmpty else { return false }
        // On a 402pt phone the row is 354pt. Keep 76pt for add + spacing
        // and 128pt for insets, mic and send, leaving 150pt for a single line.
        let textWidth = width - 76 - 128
        return textWidth < 44 || draft.contains(where: \.isNewline)
            || measuredDraftLines(width: textWidth, lineLimit: 2) > 1
    }

    private func compactComposer(width: CGFloat, available: CGFloat, totalHeight: CGFloat) -> some View {
        let empty = draft.isEmpty
        let sendVisible = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isSending
        let full = mainTextExpanded
        let tall = full || needsHalfEditor(width: width)
        let singleHeight = max(60, ceil(composerLineHeight) + 24)
        let cardHeight = full ? max(152, totalHeight - 12) : max(164, floor(available / 2))
        let showRealtime = empty && !editorFocused && !tall && !model.isSending
        let trailing: CGFloat = sendVisible ? 108 : 50
        return HStack(alignment: .center, spacing: 16) {
            if !tall {
                attachmentButton(iconSize: 20, enclosingCircle: true, measured: true)
            }
            textInput(expanded: false)
                .padding(.leading, tall ? 16 : 20)
                .padding(.trailing, tall ? 16 : trailing)
                .frame(maxWidth: .infinity)
                .frame(height: tall ? max(32, cardHeight - 112) : singleHeight - 20)
                .frame(height: tall ? cardHeight : singleHeight)
                .overlay(alignment: .topTrailing) {
                    if tall { mainEditorHeader }
                }
                .overlay(alignment: tall ? .bottom : .trailing) {
                    if tall {
                        HStack(spacing: 0) {
                            attachmentButton(iconSize: 20, enclosingCircle: false, measured: true)
                            microphoneButton(compact: false)
                            Spacer(minLength: 0)
                            sendButton(visible: sendVisible)
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    } else {
                        HStack(spacing: 6) {
                            microphoneButton(compact: empty)
                            sendButton(visible: sendVisible)
                        }
                        .padding(.trailing, 8)
                    }
                }
                .background { material(RoundedRectangle(cornerRadius: tall ? 24 : 30)) }
#if !NURI_PUBLIC
            if showRealtime { realtimeButton }
#endif
        }
        .accessibilityIdentifier("alpha0-chat-composer-row")
    }

    private var mainEditorHeader: some View {
        HStack {
            if mainTextExpanded {
                Text(t("Edit message", "编辑消息", "編輯訊息"))
                    .font(.system(size: 16))
                    .foregroundStyle(ChatStyle.ink)
            }
            Spacer(minLength: 0)
            if mainTextExpanded {
                composerIcon("AlphaChatComposerCollapse", size: 20,
                             label: t("Collapse composer", "收起输入", "收起輸入"), action: closeExpandedEditor)
                    .accessibilityIdentifier("alpha-chat-collapse")
            } else {
                expandButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    // Match the TextEditor when measuring CJK and mixed-language line breaks.
    private var editorFont: UIFont {
        push == nil ? ChatComposerFont.platform(size: composerFontSize, language: chatLanguage) : NuriTheme.platformFont()
    }

    private func measuredDraftLines(width: CGFloat, lineLimit: Int) -> Int {
        let draft = push == nil ? self.draft : model.pending?.text ?? self.draft
        guard !draft.isEmpty, width > 0, lineLimit > 1 else { return 1 }
        let paragraph = NSMutableParagraphStyle()
        let line = ceil(composerLineHeight)
        paragraph.minimumLineHeight = line
        paragraph.maximumLineHeight = line
        let text = draft.hasSuffix("\n") ? draft + "\u{200B}" : draft
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: editorFont, .paragraphStyle: paragraph],
            context: nil
        )
        return max(1, min(lineLimit, Int(ceil(bounds.height / line))))
    }

    private func textInput(expanded: Bool) -> some View {
        let font = editorFont
        let styledFont = push == nil ? Font(font as CTFont) : Font(font)
        return TextEditor(text: $composerText.text)
            .font(styledFont)
            .lineSpacing(max(0, ceil(composerLineHeight) - font.lineHeight))
            .foregroundStyle(push == nil ? ChatStyle.ink : NuriTheme.secondary)
            .modifier(AlphaChatEditorBackground())
            .focused(expanded ? $expandedEditorFocused : $editorFocused)
            .disabled(editorBlocked)
            .padding(.horizontal, -5)
            .overlay(alignment: .topLeading) {
                if draft.isEmpty {
                    Text(push != nil ? (voiceBusy ? t("Listening…", "正在听…", "正在聽…") : t("Ask Nuri more…", "继续问问 Nuri…", "繼續問問 Nuri…")) : t("Say something to Nuri…", "和 Nuri 说点什么…", "和 Nuri 說點什麼…"))
                        .font(styledFont)
                        .foregroundStyle(ChatStyle.secondary)
                        .lineLimit(1)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(t("Message to Nuri", "给 Nuri 的消息", "給 Nuri 的訊息"))
            .accessibilityIdentifier(expanded ? "alpha0-chat-expanded-input" : "alpha0-chat-input")
            .accessibilityAction(named: Text(t("Expand composer", "展开输入", "展開輸入"))) {
                guard !expanded else { return }
                openExpandedEditor()
            }
    }

    private func mediaComposer(available: CGFloat) -> some View {
        let line = ceil(composerLineHeight)
        let height = max(156 + line, min(available, max(156 + max(52, 2 * line + 4), floor(available / 2)))) - 156
        return VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                attachmentTray
                expandButton
            }
            .frame(height: 72)
            textInput(expanded: false).frame(height: height)
            HStack(spacing: 0) {
                attachmentButton(iconSize: 20, enclosingCircle: false, measured: true)
                microphoneButton(compact: false)
                Spacer(minLength: 0)
                sendButton(visible: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background { material(RoundedRectangle(cornerRadius: 24)) }
    }

    private var fullComposer: some View {
        VStack(spacing: 8) {
            HStack {
                Text(t("Edit message", "编辑消息", "編輯訊息"))
                    .font(.system(size: 16))
                    .foregroundStyle(ChatStyle.ink)
                Spacer(minLength: 0)
                composerIcon("AlphaChatComposerCollapse", size: 20,
                             label: t("Collapse composer", "收起输入", "收起輸入"), action: closeExpandedEditor)
            }
            if !attachments.isEmpty { attachmentTray.frame(height: 72) }
            textInput(expanded: true).frame(maxHeight: .infinity)
            HStack(spacing: 0) {
                attachmentButton(iconSize: 20, enclosingCircle: false, measured: false)
                microphoneButton(compact: false)
                Spacer(minLength: 0)
                sendButton(visible: canSend || model.isSending)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background { material(RoundedRectangle(cornerRadius: 24)) }
        .frame(maxWidth: 600)
        .padding(.horizontal, 24)
        .padding(.bottom, expandedEditorFocused ? 0 : 12)
        .task { expandedEditorFocused = true }
        .accessibilityAction(.escape, closeExpandedEditor)
    }

    private var expandButton: some View {
        composerIcon("AlphaChatComposerExpand", size: 20,
                     label: t("Expand composer", "展开输入", "展開輸入"), action: openExpandedEditor)
            .accessibilityIdentifier("alpha0-chat-expand")
    }

    private func openExpandedEditor() {
        guard !composerBlocked else { return }
        if push == nil && attachments.isEmpty {
            editorFocused = true
        } else {
            editorFocused = false
        }
        expandedEditor = true
    }

    private func closeExpandedEditor() {
        expandedEditorFocused = false
        expandedEditor = false
    }

    private func microphoneButton(compact: Bool) -> some View {
        composerIcon(compact ? "AlphaChatComposerMic" : "AlphaChatComposerMicSmall", size: compact ? 24 : 20,
                     label: t("Record a voice message", "录音", "錄音")) {
            closeExpandedEditor()
            editorFocused = false
            startRecording()
        }
        .disabled(composerBlocked)
        .opacity(composerBlocked ? 0.4 : 1)
    }

    @ViewBuilder
    private func sendButton(visible: Bool) -> some View {
        if model.isSending {
            buttonIcon("stop.circle", label: t("Stop reply", "停止回复", "停止回覆")) { interruptReply() }
        } else if visible {
            composerIcon("AlphaChatComposerSend", size: 20, label: t("Send", "发送", "傳送")) {
                closeExpandedEditor()
                startNewMessage(draft)
            }
            .background(ChatStyle.coral, in: Circle())
            .disabled(!canSend)
            .opacity(canSend ? 1 : 0.4)
        }
    }

#if !NURI_PUBLIC
    private func openRealtimeVoice() {
        guard !composerBlocked, !selectingAttachments, attachmentPreview == nil else { return }
        closeExpandedEditor()
        editorFocused = false
        stopReading()
        cancelRecording()
        presentingLiveVoice = true
    }

#endif
    private func attachmentButton(iconSize: CGFloat, enclosingCircle: Bool, measured: Bool) -> some View {
        let blocked = composerBlocked || attachments.count >= 10
        let size: CGFloat = enclosingCircle ? 60 : 44
        return Button {
            closeExpandedEditor()
            editorFocused = false
            stopReading()
            mediaError = nil
            withAnimation(.easeInOut(duration: 0.16)) { selectingAttachments = true }
        } label: {
            Group {
                if push != nil {
                    NuriIcon(name: "plus", size: iconSize)
                } else {
                    Image(iconSize == 24 ? "AlphaChatComposerPlus" : "AlphaChatComposerPlusSmall")
                        .resizable().scaledToFit()
                }
            }
                .frame(width: iconSize, height: iconSize)
                .opacity(blocked ? 0.4 : 1)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            if enclosingCircle { material(Circle()) }
        }
        .background {
            if measured {
                GeometryReader { geometry in
                    Color.clear.preference(key: AlphaChatAttachAnchor.self, value: geometry.frame(in: .named("alpha0-chat")))
                }
            }
        }
        .accessibilityLabel(t("Add photos or videos", "添加照片或视频", "加入照片或影片"))
        .accessibilityIdentifier("alpha0-chat-attach")
        .disabled(blocked)
    }

    private func attachmentMenu(width: CGFloat) -> some View {
        let x = min(max(0, width - 60), max(0, attachmentAnchor.midX - 30))
        let y = max(0, attachmentAnchor.midY - 30 - 104 - 12)
        return GeometryReader { _ in
            Button(action: closeAttachmentMenu) { Color.clear.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(t("Cancel", "取消"))
                .ignoresSafeArea()
            VStack(spacing: 0) {
                composerIcon("AlphaChatAttachmentCamera", size: 20, label: t("Camera", "相机", "相機")) {
                    selectAttachment(.camera)
                }
                .accessibilityIdentifier("alpha0-chat-attachment-camera")
                composerIcon("AlphaChatAttachmentAlbum", size: 20, label: t("Photo library", "相册", "相簿")) {
                    selectAttachment(.library)
                }
                .accessibilityIdentifier("alpha0-chat-attachment-library")
            }
            .frame(width: 60, height: 104)
            .background { material(RoundedRectangle(cornerRadius: 24)) }
            .position(x: x + 30, y: y + 52)
            .accessibilityAction(.escape, closeAttachmentMenu)
            .accessibilityIdentifier("alpha0-chat-attachment-menu")
        }
        .transition(.opacity)
    }

    private func closeAttachmentMenu() {
        withAnimation(.easeInOut(duration: 0.16)) { selectingAttachments = false }
    }

    private func selectAttachment(_ source: AlphaChatAttachmentSource) {
        guard selectingAttachments, !composerBlocked, attachments.count < 10 else { return }
        closeAttachmentMenu()
        let work = UUID()
        attachmentWork = work
        guard source == .camera else {
            attachmentSource = source
            return
        }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            attachmentWork = nil
            mediaError = t("Could not open the camera. Please try again.", "无法打开相机，请重试", "無法開啟相機，請重試")
            return
        }
        Task {
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
            default: granted = false
            }
            guard attachmentWork == work else { return }
            if granted {
                attachmentSource = source
            } else {
                attachmentWork = nil
                mediaError = t("Allow camera access in Settings to take a photo.", "需要相机权限才能拍照，请在系统设置中允许", "需要相機權限才能拍照，請在系統設定中允許")
            }
        }
    }

    private func material<S: Shape>(_ shape: S) -> some View {
        ZStack {
            shape.fill(.regularMaterial)
            shape.fill(ChatStyle.cream.opacity(0.64))
        }
        .shadow(color: ChatStyle.secondary.opacity(0.18), radius: 8, y: 1)
    }

    private func composerIcon(_ asset: String, size: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if push != nil && asset == "AlphaChatComposerMicSmall" {
                    Image(systemName: "mic").font(.system(size: size)).foregroundStyle(ChatStyle.accent)
                } else {
                    Image(asset).resizable().scaledToFit()
                }
            }
                .frame(width: size, height: size)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var attachmentTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(attachments.enumerated()), id: \.element.id) { index, item in
                    attachmentTile(item, number: index + 1)
                }
            }
        }
        .frame(height: 72)
    }

    private func attachmentTile(_ item: AlphaChatAttachment, number: Int) -> some View {
        let kind = item.video == nil ? t("photo", "照片") : t("video", "视频", "影片")
        let preview = t("Preview \(kind) \(number)", "预览\(kind) \(number)", "預覽\(kind) \(number)")
        let remove = t("Remove \(kind) \(number)", "移除\(kind) \(number)")
        return ZStack(alignment: .topTrailing) {
            Button {
                closeExpandedEditor()
                editorFocused = false
                stopReading()
                attachmentPreview = item
            } label: {
                ZStack {
                    if let bytes = item.thumbnail, let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFill().frame(width: 72, height: 72)
                    }
                    if let video = item.video {
                        Image("AlphaChatAttachmentPlay")
                            .resizable().frame(width: 20, height: 20)
                            .frame(width: 30, height: 30)
                            .background(Color(red: 227 / 255, green: 214 / 255, blue: 237 / 255).opacity(0.96), in: Circle())
                            .offset(y: -4)
                        Text(video.durationLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(ChatStyle.ink)
                            .frame(width: 42, height: 18)
                            .background { material(RoundedRectangle(cornerRadius: 6)) }
                            .frame(width: 72, height: 72, alignment: .bottomTrailing)
                            .padding([.bottom, .trailing], 4)
                    }
                }
                .frame(width: 72, height: 72)
                .background { material(RoundedRectangle(cornerRadius: 12)) }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(preview)
            .accessibilityAction(named: Text(remove)) { attachments.removeAll { $0.id == item.id } }
            Button {
                attachments.removeAll { $0.id == item.id }
                mediaError = nil
            } label: {
                Image("AlphaChatAttachmentRemove").resizable().frame(width: 20, height: 20)
                    .frame(width: 24, height: 24)
                    .background { material(Circle()) }
                    .frame(width: 28, height: 28, alignment: .bottomLeading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(remove)
        }
        .disabled(composerBlocked)
    }

    private var voiceComposer: some View {
        HStack(spacing: 8) {
            buttonIcon("xmark", label: t("Cancel recording", "取消录音")) { cancelRecording() }
            if recordingRequest != nil || transcribeID != nil {
                ProgressView()
                    .accessibilityLabel(t("Preparing voice", "正在处理语音"))
                Spacer()
                Text(recordingRequest != nil ? t("Starting…", "正在启动…") : t("Transcribing…", "正在转写…"))
                    .font(.footnote).foregroundStyle(ChatStyle.secondary)
            } else if let recording {
                Text(String(format: "%d:%02d", recordingSeconds / 60, recordingSeconds % 60))
                    .font(.system(.body, design: .monospaced)).foregroundStyle(ChatStyle.ink)
                    .lineLimit(1).minimumScaleFactor(0.65)
                DictationWaveform(recorder: recording)
                composerIcon("AlphaChatVoiceStop", size: 32, label: t("Stop recording", "停止录音")) {
                    endRecording(send: false)
                }
                composerIcon("AlphaChatVoiceSend", size: 32, label: t("Send recording", "发送录音")) {
                    endRecording(send: true)
                }
            }
        }
        .frame(minHeight: 60)
        .padding(.horizontal, 8)
        .background { material(Capsule()) }
    }

    private var editorBlocked: Bool {
        !aiAllowed || connecting || (model.pending != nil && model.deliveryID == nil)
            || attachmentWork != nil || presentingLiveVoice
            || (push != nil && (voiceBusy || model.stopping || (push?.reader == nil && model.sessionID == nil)))
    }

    private var composerBlocked: Bool {
        // Drafting a follow-up is independent of the in-flight request.
        // Only one submission or voice operation may own the session.
        editorBlocked || model.pending != nil || (push == nil && model.sessionID == nil)
    }

    private var canSend: Bool {
        !composerBlocked && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    private func editFailedQuestion(_ pending: AlphaChatDraft) {
        guard push != nil, sendTask == nil, !model.stopping else { return }
        // A retry can reference a server-side photo. Keep that question in history
        // rather than silently turning the retry into a new text-only message.
        if pending.reuse_image == true {
            if model.takeBackQuestion(pending.clientMessageID) { Task { await model.refresh() } }
            return
        }
        let photos = pending.photos.compactMap(AlphaChatAttachment.init(restoring:))
        guard photos.count == pending.photos.count, attachments.count + photos.count <= 10 else {
            mediaError = t("Could not restore the photos. Your draft is still saved.", "无法恢复照片，草稿仍保留。", "無法恢復照片，草稿仍保留。")
            return
        }
        guard model.takeBackQuestion(pending.clientMessageID) else { return }
        draft = [pending.text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
        attachments = photos + attachments
        mediaError = nil
        editorFocused = true
    }

    private func startNewMessage(_ input: String) {
        guard !composerBlocked, sendTask == nil else { return }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        if push != nil && !AlphaChatDraft.validQuestion(text) {
            draft = input
            mediaError = t("Please shorten your question to 6,000 characters.", "请将追问缩短至 6000 字以内。", "請將追問縮短至 6000 字以內。")
            return
        }
        if push != nil { mediaError = nil }
        if attachments.contains(where: { $0.video != nil }) {
            mediaError = t("Videos stay in your draft. Remove them before sending photos to Nuri.", "视频会保留在草稿中。向 Nuri 发送照片前，请先移除视频。", "影片會保留在草稿中。傳送照片給 Nuri 前，請先移除影片。")
            if !text.isEmpty { draft = input }
            return
        }
        if push?.reader != nil && model.sessionID == nil {
            editorFocused = false
            connecting = true
            openingTask = Task {
                defer { connecting = false; openingTask = nil }
                await model.open(aiAllowed: aiAllowed)
                guard !Task.isCancelled, model.sessionID != nil else { return }
                chatting = true
                connecting = false
                if model.pending == nil { startNewMessage(input) }
            }
            return
        }
        if push != nil { chatting = true; editorFocused = false }
        if model.prepare(text: text, photos: attachments.compactMap(\.dataURI), locale: locale) {
            stopReading()
            draft = ""
            attachments.removeAll()
            deliver()
        }
    }

    private func deliver() {
        guard aiAllowed, !model.isSending, sendTask == nil else { return }
        let owner = UUID()
        sendOwner = owner
        sendTask = Task {
            defer {
                if sendOwner == owner {
                    sendOwner = nil
                    sendTask = nil
                }
            }
            await model.deliver(aiAllowed: aiAllowed)
        }
    }

    private func interruptReply(timedOut: Bool = false) {
        sendTask?.cancel()
        if model.interruptMain(timedOut: timedOut) {
            sendOwner = nil
            sendTask = nil
        }
    }

    private var readReplyLabel: String {
#if NURI_PUBLIC
        return t("Read reply aloud", "朗读回复", "朗讀回覆")
#else
        return t("Read reply aloud with AI voice", "用 AI 语音朗读回复", "用 AI 語音朗讀回覆")
#endif
    }

    private func readReply(_ message: AlphaChatMessage) {
        let toggleOff = readingReplyID == message.id
        stopReading()
        guard !toggleOff && aiAllowed && !voiceBusy else { return }
        mediaError = nil
        readingReplyID = message.id
        replyTask = Task {
            defer {
                if !Task.isCancelled && readingReplyID == message.id { stopReading() }
            }
            do {
#if NURI_PUBLIC
                guard let text = message.text else { throw AlphaChatFailure.malformedResponse }
                try await AlphaLocalSpeech.speak(text, locale: chatLanguage, voice: .marin)
#else
                try Task.checkCancellation()
                let grant = try await AlphaVoiceAccess.shared.authorize(token: token)
                try await model.readAudio(message, grant: grant) { audio in
                    try grant.validate(token: token)
                    guard readingReplyID == message.id, !voiceBusy else { throw CancellationError() }
                    let player = try AlphaVoiceClip(data: audio)
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playback, mode: .spokenAudio, options: [])
                    try session.setActive(true)
                    replyPlayer = player
                    try await player.play()
                    try grant.validate(token: token)
                    guard readingReplyID == message.id, !voiceBusy else { throw CancellationError() }
                }
#endif
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, readingReplyID == message.id else { return }
                model.recoverIfUnauthorized(error)
#if !NURI_PUBLIC
                if let failure = error as? AlphaVoiceError {
                    mediaError = failure.localizedDescription
                    return
                }
#endif
                mediaError = t("Couldn’t play this reply. Please try again.", "这条回复暂时无法朗读，请重试。", "這則回覆暫時無法朗讀，請重試。")
            }
        }
    }

    private func stopReading() {
        replyTask?.cancel()
        replyTask = nil
        let wasPlaying = replyPlayer != nil
        replyPlayer?.stop()
        replyPlayer = nil
        readingReplyID = nil
        if wasPlaying { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func startRecording() {
        guard !composerBlocked, recording == nil, recordingRequest == nil else { return }
        stopReading()
        mediaError = nil
        let attempt = UUID()
        recordingRequest = attempt
        AVAudioSession.sharedInstance().requestRecordPermission { allowed in
            Task { @MainActor in
                guard recordingRequest == attempt else { return }
                recordingRequest = nil
                guard allowed, aiAllowed else {
                    mediaError = t("Allow microphone access in Settings to record.", "请在系统设置中允许访问麦克风后再录音。")
                    return
                }
                let session = AVAudioSession.sharedInstance()
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("nuri-voice-\(UUID().uuidString).m4a")
                do {
                    try session.setCategory(.record, mode: .default, options: [])
                    try session.setActive(true)
                    let recorder = try AVAudioRecorder(url: url, settings: [
                        AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 24_000,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000,
                    ])
                    recorder.isMeteringEnabled = true
                    guard recorder.record(forDuration: 61) else { throw AlphaChatFailure.malformedResponse }
                    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
                    recording = recorder
                    recordingSeconds = 0
                    recordingTask = Task {
                        for seconds in 1...60 {
                            do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                            catch { return }
                            recordingSeconds = seconds
                        }
                        endRecording(send: false)
                    }
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    mediaError = t("Couldn’t start recording.", "无法开始录音。")
                }
            }
        }
    }

    private func endRecording(send: Bool) {
        guard let recorder = recording else { return }
        recording = nil
        recordingTask?.cancel()
        recordingTask = nil
        recorder.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let url = recorder.url
        let requestID = UUID()
        transcribeID = requestID
        transcribeTask = Task {
            defer {
                try? FileManager.default.removeItem(at: url)
                if transcribeID == requestID {
                    transcribeID = nil
                    transcribeTask = nil
                }
            }
            do {
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                guard !bytes.isEmpty, bytes.count <= 3_000_000 else { throw AlphaChatFailure.malformedResponse }
                let spoken = try await model.transcribe(bytes, locale: locale)
                try Task.checkCancellation()
                guard transcribeID == requestID else { return }
                guard !spoken.isEmpty else {
                    mediaError = t("No speech was recognized. Please retry.", "没有听清，请再说一次。")
                    return
                }
                if push != nil {
                    let separator = draft.isEmpty || draft.last?.isWhitespace == true ? "" : "\n"
                    draft += separator + spoken
                    editorFocused = true
                } else {
                    let prefix = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft = prefix.isEmpty ? spoken : prefix + " " + spoken
                    if send { startNewMessage(draft) }
                }
            } catch is CancellationError {
                return
            } catch {
                model.recoverIfUnauthorized(error)
                if transcribeID == requestID {
                    mediaError = t("Couldn’t transcribe this recording.", "录音转写失败，请重试。")
                }
            }
        }
    }

    private func cancelRecording() {
        recordingRequest = nil
        recordingTask?.cancel()
        recordingTask = nil
        transcribeID = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        if let recorder = recording {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        recording = nil
    }

    private var chatLanguage: String {
        let id = locale.identifier.lowercased().replacingOccurrences(of: "_", with: "-")
        if !id.hasPrefix("zh") { return "en" }
        return ["zh-hant", "zh-tw", "zh-hk", "zh-mo"].contains(where: id.hasPrefix) ? "zh-TW" : "zh-CN"
    }

    private func t(_ english: String, _ chinese: String, _ traditional: String? = nil) -> String {
        localizedChatCopy(chatLanguage, english, chinese, traditional)
    }
}

private struct MainChatViewportHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct PushDockHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct PushTranscriptKeyboard: ViewModifier {
    let enabled: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            if #available(iOS 16, *) {
                content.scrollDismissesKeyboard(.interactively).accessibilityIdentifier("conversationScroll")
            } else { content.accessibilityIdentifier("conversationScroll") }
        } else { content }
    }
}

private struct PushReplyFeedbackForm: View {
    let title, done, note: String
    let labels: [String]
    @Binding var selection: Set<Int>
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if #available(iOS 16, *) {
            form.presentationDetents([.height(220), .medium]).presentationDragIndicator(.visible)
        } else { form }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(title).font(NuriTheme.font(18, bold: true))
                    Spacer(minLength: 0)
                    Button(done) { dismiss() }
                        .font(NuriTheme.font(14)).frame(minWidth: 44, minHeight: 44)
                }
                Text(note).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                    .foregroundColor(NuriTheme.secondary)
                if #available(iOS 16, *) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { reasons }
                        VStack(alignment: .leading, spacing: 4) { reasons }
                    }
                } else { VStack(alignment: .leading, spacing: 4) { reasons } }
            }
            .padding(.horizontal, 24).padding(.top, 12)
            .foregroundColor(NuriTheme.ink).tint(NuriTheme.accent)
        }
    }

    private var reasons: some View {
        ForEach(labels.indices, id: \.self) { i in
            let selected = selection.contains(i)
            Button {
                if selected { selection.remove(i) } else { selection.insert(i) }
            } label: {
                Text(labels[i]).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).fixedSize()
                    .padding(.horizontal, 10).frame(height: 44)
                    .background(selected ? NuriTheme.accent.opacity(0.14) : .clear, in: Capsule())
                    .overlay(Capsule().stroke(selected ? NuriTheme.accent.opacity(0.5) : .clear, lineWidth: 1))
            }.buttonStyle(StableButtonStyle()).accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

// Match the original voice bar. Keep only a short history of loudness, never audio.
private struct DictationTrace {
    static let interval: UInt64 = 70_000_000
    static let height: CGFloat = 26
    private(set) var heights = Array(repeating: CGFloat(3), count: 32)

    mutating func append(decibels: Float) {
        guard decibels.isFinite else { return }
        let level = min(1, sqrt(5 * pow(10, Double(min(0, decibels)) / 20)))
        heights.removeFirst()
        heights.append(3 + (Self.height - 3) * CGFloat(level))
    }

    func bars(width: CGFloat) -> [CGRect] {
        guard width > 0 else { return [] }
        let barWidth = min(3, width / CGFloat(heights.count) * 0.68)
        let step = (width - barWidth) / CGFloat(heights.count - 1)
        return heights.enumerated().map { index, height in
            CGRect(x: CGFloat(index) * step, y: (Self.height - height) / 2,
                   width: barWidth, height: height)
        }
    }
}

private struct DictationWaveform: View {
    let recorder: AVAudioRecorder
    @State private var trace = DictationTrace()

    var body: some View {
        Canvas { context, size in
            for bar in trace.bars(width: size.width) {
                context.fill(Path(roundedRect: bar, cornerRadius: bar.width / 2),
                             with: .color(ChatStyle.ink))
            }
        }
        .frame(minWidth: 24, maxWidth: .infinity)
        .frame(height: DictationTrace.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // Only the meter redraws. SwiftUI cancels sampling when the recording UI leaves.
        .task(id: ObjectIdentifier(recorder)) { @MainActor in
            trace = DictationTrace()
            while !Task.isCancelled {
                if recorder.isRecording {
                    recorder.updateMeters()
                    trace.append(decibels: recorder.averagePower(forChannel: 0))
                } else {
                    trace = DictationTrace()
                }
                do { try await Task.sleep(nanoseconds: DictationTrace.interval) }
                catch { return }
            }
        }
    }
}

private enum ChatStyle {
    static let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    static let secondary = Color(red: 112 / 255, green: 106 / 255, blue: 116 / 255)
    static let cream = Color(red: 1, green: 250 / 255, blue: 242 / 255)
    static let coral = Color(red: 235 / 255, green: 129 / 255, blue: 131 / 255)
    static let accent = Color(red: 115 / 255, green: 92 / 255, blue: 132 / 255)
}

private struct AlphaChatAttachAnchor: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty { value = next }
    }
}

private enum ChatComposerFont {
    private static let simplifiedName: String? = {
        guard let asset = NSDataAsset(name: "AlphaChatSimplifiedFont"),
              let provider = CGDataProvider(data: asset.data as CFData),
              let font = CGFont(provider),
              let name = font.postScriptName else { return nil }
        let registeredName = name as String
        return CTFontManagerRegisterGraphicsFont(font, nil) || UIFont(name: registeredName, size: 16) != nil
            ? registeredName : nil
    }()

    static func platform(size: CGFloat, language: String) -> UIFont {
        if language == "zh-CN", let simplifiedName, let font = UIFont(name: simplifiedName, size: size) { return font }
        return .systemFont(ofSize: size)
    }
}

private struct AlphaChatEditorBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content.opacity(0.9).blendMode(.multiply)
        }
    }
}

@MainActor
private struct ChatPhotoThumbnails: View {
    let message: AlphaChatMessage
    let model: AlphaChatModel
    let open: () -> Void
    @State private var thumbnails: [String?] = []
    @State private var requested = false

    var body: some View {
        Button(action: open) {
            if !thumbnails.isEmpty {
                photoTiles(thumbnails)
            } else {
                Label(AlphaLanguage.text("查看照片", "View photos"), systemImage: "photo.on.rectangle")
                    .font(.footnote)
                    .frame(minHeight: 44)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AlphaLanguage.text("查看照片", "View photos"))
        .task(id: model.sessionID == nil ? nil : message.id) {
            guard model.sessionID != nil, !requested else { return }
            do {
                thumbnails = try await model.photoThumbnails(message)
                requested = !Task.isCancelled
            } catch {
                if !Task.isCancelled { model.recoverIfUnauthorized(error) }
            }
        }
    }
}

private func photoTiles(_ items: [String?]) -> some View {
    LazyVGrid(columns: Array(repeating: GridItem(.fixed(60), spacing: 6), count: min(items.count, 3)), spacing: 6) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            Group {
                if let item, let comma = item.firstIndex(of: ","),
                   let bytes = Data(base64Encoded: String(item[item.index(after: comma)...])),
                   let image = UIImage(data: bytes) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(ChatStyle.secondary)
                }
            }
            .frame(width: 60, height: 60)
            .background(ChatStyle.cream)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
    .accessibilityHidden(true)
}

private struct AlphaChatReport: View {
    @Environment(\.dismiss) private var dismiss
    let send: (AlphaChatReportReason, String) async throws -> Void
    @State private var reason = AlphaChatReportReason.harmful
    @State private var note = ""
    @State private var sending = false
    @State private var error: String?

    var body: some View {
        NavigationView {
            Form {
                Picker(AlphaLanguage.text("原因", "Reason"), selection: $reason) {
                    ForEach(AlphaChatReportReason.allCases, id: \.self) { value in Text(value.label).tag(value) }
                }.pickerStyle(.inline)
                Section(AlphaLanguage.text("补充说明（可选）", "Additional details (optional)")) {
                    TextEditor(text: $note).frame(minHeight: 90)
                        .onChange(of: note) { newValue in
                            if newValue.count > 500 { note = String(newValue.prefix(500)) }
                        }
                }
                if let error { Text(error).foregroundStyle(Color.red) }
            }
            .navigationTitle(AlphaLanguage.text("举报这条回复", "Report this reply"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(AlphaLanguage.text("取消", "Cancel")) { dismiss() }.disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AlphaLanguage.text("提交", "Submit")) { submit() }.disabled(sending)
                }
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(sending)
    }

    private func submit() {
        guard !sending else { return }
        sending = true
        error = nil
        Task {
            defer { sending = false }
            do {
                try await send(reason, note)
                dismiss()
            } catch {
                self.error = AlphaLanguage.text("举报未能提交，请重试。", "Couldn’t submit this report. Please retry.")
            }
        }
    }
}

private enum AlphaChatReportReason: String, CaseIterable, Codable {
    case harmful, offensive, misleading, other

    var label: String {
        switch self {
        case .harmful: return AlphaLanguage.text("可能造成伤害", "Harmful")
        case .offensive: return AlphaLanguage.text("冒犯性内容", "Offensive")
        case .misleading: return AlphaLanguage.text("不准确或误导", "Misleading")
        case .other: return AlphaLanguage.text("其他", "Other")
        }
    }
}

private struct AlphaChatReportRequest: Encodable {
    let reason: AlphaChatReportReason
    let note: String?
}

private struct AlphaChatReportResult: Decodable {
    let reported: Bool
}

#if !NURI_PUBLIC
private struct AlphaChatReplyAudio: Decodable {
    let voice: String
    let mimeType: String
    let audioBase64: String
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case voice
        case mimeType = "mime_type"
        case audioBase64 = "audio_base64"
        case hasMore = "has_more"
    }

    func checkedWAV(for expected: AlphaVoice) throws -> Data {
        guard voice == expected.rawValue else { throw AlphaVoiceError.mismatch }
        guard mimeType.lowercased() == "audio/wav", audioBase64.utf8.count <= 3_600_000,
              let audio = Data(base64Encoded: audioBase64), AlphaAPI.isVoiceWAV(audio) else {
            throw AlphaChatFailure.malformedResponse
        }
        return audio
    }
}
#endif

private struct AlphaChatTranscribeRequest: Encodable {
    let audioBase64: String
    let locale: String

    enum CodingKeys: String, CodingKey {
        case audioBase64 = "audio_base64"
        case locale
    }
}

private struct AlphaChatTranscription: Decodable {
    let text: String
}

private enum AlphaChatAttachmentSource: String, Identifiable {
    case camera, library
    var id: String { rawValue }
}

func localizedChatCopy(_ language: String, _ english: String, _ chinese: String, _ traditional: String? = nil) -> String {
    switch language {
    case "zh-CN": return chinese
    case "zh-TW": return traditional ?? chinese
    default: return english
    }
}

private enum AlphaChatAttachmentError: Error {
    case tooLarge, unsupported, unavailable

    func text(language: String) -> String {
        switch self {
        case .tooLarge:
            return localizedChatCopy(language, "This file is too large. Choose a smaller file.",
                                     "文件过大，请选择小一些的照片或视频。", "檔案過大，請選擇小一點的照片或影片。")
        case .unsupported:
            return localizedChatCopy(language, "This media format cannot be opened.",
                                     "无法打开这个媒体格式，请重新选择。", "無法開啟這個媒體格式，請重新選擇。")
        case .unavailable:
            return localizedChatCopy(language, "Could not prepare this media. Please try again.",
                                     "媒体准备失败，请重试。", "媒體準備失敗，請重試。")
        }
    }
}

private struct AlphaChatAttachment: Identifiable, Sendable {
    private enum Content: Sendable {
        case photo(Data)
        case video(AlphaChatVideo)
    }

    let id = UUID()
    private let content: Content

    var video: AlphaChatVideo? {
        if case .video(let video) = content { return video }
        return nil
    }

    var thumbnail: Data? {
        switch content {
        case .photo(let bytes): return bytes
        case .video(let video): return video.thumbnail
        }
    }

    var dataURI: String? {
        guard case .photo(let jpeg) = content else { return nil }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    init(video: AlphaChatVideo) { content = .video(video) }
    private init(photo: Data) { content = .photo(photo) }
    init?(restoring uri: String) {
        let prefix = "data:image/jpeg;base64,"
        guard uri.hasPrefix(prefix), let data = Data(base64Encoded: String(uri.dropFirst(prefix.count))) else { return nil }
        content = .photo(data)
    }

    static func compress(_ image: UIImage) throws -> AlphaChatAttachment {
        let size = image.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { throw AlphaChatAttachmentError.unsupported }
        // Keep the existing Alpha batch-photo payload bounded.
        for maxDimension in [1280.0, 960.0, 640.0] {
            let scale = min(1, maxDimension / max(size.width, size.height))
            let target = CGSize(width: max(1, (size.width * scale).rounded()),
                                height: max(1, (size.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let bytes = UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: 0.76) { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: target))
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            if !bytes.isEmpty && bytes.count <= 215_000 { return AlphaChatAttachment(photo: bytes) }
        }
        throw AlphaChatAttachmentError.tooLarge
    }

    static func libraryPhoto(_ url: URL) throws -> AlphaChatAttachment {
        let maximumBytes = 25 * 1024 * 1024
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes <= maximumBytes else {
            throw AlphaChatAttachmentError.tooLarge
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1280,
              ] as CFDictionary) else { throw AlphaChatAttachmentError.unsupported }
        return try compress(UIImage(cgImage: image))
    }
}

private final class AlphaChatVideoFile: Sendable {
    let url: URL

    init(copying source: URL) throws {
        let maximumBytes = 100 * 1024 * 1024
        let info = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw AlphaChatAttachmentError.unsupported }
        guard let bytes = info.fileSize, bytes <= maximumBytes else { throw AlphaChatAttachmentError.tooLarge }
        let fileExtension = UTType(filenameExtension: source.pathExtension)?.conforms(to: .movie) == true
            ? source.pathExtension : "mov"
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpha0-draft-" + UUID().uuidString)
            .appendingPathExtension(fileExtension)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        url = destination
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

private struct AlphaChatVideo: Sendable {
    let file: AlphaChatVideoFile
    let duration: TimeInterval
    let thumbnail: Data?

    var durationLabel: String {
        let seconds = Int(duration)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    init(file: AlphaChatVideoFile) async throws {
        let asset = AVURLAsset(url: file.url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, try await asset.load(.isPlayable) else { throw AlphaChatAttachmentError.unsupported }
        guard duration <= 120 else { throw AlphaChatAttachmentError.tooLarge }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 200, height: 200)
        generator.appliesPreferredTrackTransform = true
        let thumbnail: Data? = await withCheckedContinuation { continuation in
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, image, _, _, _ in
                continuation.resume(returning: image.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.8) })
            }
        }
        self.file = file
        self.duration = duration
        self.thumbnail = thumbnail
    }
}

private struct AlphaChatAttachmentPicker: UIViewControllerRepresentable {
    let source: AlphaChatAttachmentSource
    let limit: Int
    let onResult: (Result<[AlphaChatAttachment], AlphaChatAttachmentError>) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIViewController {
        if source == .camera {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = (UIImagePickerController.availableMediaTypes(for: .camera) ?? [UTType.image.identifier])
                .filter { $0 == UTType.image.identifier || $0 == UTType.movie.identifier }
            picker.videoMaximumDuration = 120
            picker.delegate = context.coordinator
            return picker
        }
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = max(1, limit)
        configuration.selection = .ordered
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(picker: self) }

    @MainActor
    final class Coordinator: NSObject, PHPickerViewControllerDelegate, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        private let picker: AlphaChatAttachmentPicker
        private var finished = false

        init(picker: AlphaChatAttachmentPicker) { self.picker = picker }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            complete {
                []
            }
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let file = (info[.mediaURL] as? URL).map { url in Result { try AlphaChatVideoFile(copying: url) } }
            let image = info[.originalImage] as? UIImage
            complete {
                if let file { return [AlphaChatAttachment(video: try await AlphaChatVideo(file: file.get()))] }
                guard let image else { throw AlphaChatAttachmentError.unsupported }
                return [try AlphaChatAttachment.compress(image)]
            }
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            complete {
                var media: [AlphaChatAttachment] = []
                for result in results.prefix(self.picker.limit) {
                    media.append(try await self.load(result.itemProvider))
                }
                return media
            }
        }

        private func complete(_ prepare: @escaping () async throws -> [AlphaChatAttachment]) {
            guard !finished else { return }
            finished = true
            picker.dismiss()
            Task {
                do { picker.onResult(.success(try await prepare())) }
                catch { picker.onResult(.failure(error as? AlphaChatAttachmentError ?? .unavailable)) }
            }
        }

        private func load(_ provider: NSItemProvider) async throws -> AlphaChatAttachment {
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                let file = try await localRepresentation(provider, for: .movie) { try AlphaChatVideoFile(copying: $0) }
                return AlphaChatAttachment(video: try await AlphaChatVideo(file: file))
            }
            guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { throw AlphaChatAttachmentError.unsupported }
            return try await localRepresentation(provider, for: .image) { try AlphaChatAttachment.libraryPhoto($0) }
        }

        private func localRepresentation<T: Sendable>(_ provider: NSItemProvider, for type: UTType,
                                                      read: @escaping @Sendable (URL) throws -> T) async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                    continuation.resume(with: Result {
                        guard let url else { throw AlphaChatAttachmentError.unavailable }
                        return try autoreleasepool { try read(url) }
                    })
                }
            }
        }
    }
}

private struct AlphaChatAttachmentPreview: View {
    @Environment(\.scenePhase) private var scenePhase
    let attachment: AlphaChatAttachment
    let language: String
    let dismiss: () -> Void
    @State private var player: AVPlayer?
    @State private var playingVideo = false
    @State private var failedVideo = false

    private var title: String {
        if attachment.video == nil { return localizedChatCopy(language, "Photo preview", "照片预览", "照片預覽") }
        return localizedChatCopy(language, "Video preview", "视频预览", "影片預覽")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.system(size: 16))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 8)
                Spacer()
                Button(action: close) {
                    Image("AlphaChatAttachmentRemove")
                        .renderingMode(.template)
                        .resizable().frame(width: 20, height: 20)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localizedChatCopy(language, "Close preview", "关闭预览", "關閉預覽"))
                .accessibilityIdentifier("alpha0-chat-attachment-preview-close")
            }
            .frame(height: 52)
            .padding(.horizontal, 12)
            Group {
                if let player {
                    ZStack {
                        AlphaChatDraftVideoPlayer(player: player)
                            .onReceive(player.publisher(for: \.timeControlStatus)) { status in
                                playingVideo = status == .playing || status == .waitingToPlayAtSpecifiedRate
                            }
                        VStack(spacing: 16) {
                            if failedVideo {
                                Text(localizedChatCopy(language, "This video could not be played.", "无法播放这个视频。", "無法播放這部影片。"))
                            }
                            if !playingVideo {
                                Button {
                                    if failedVideo, let video = attachment.video { prepareVideo(video) }
                                    (self.player ?? player).play()
                                } label: {
                                    Image("AlphaChatAttachmentPlay").renderingMode(.template)
                                        .resizable().frame(width: 20, height: 20)
                                        .frame(width: 64, height: 64)
                                        .background(.white.opacity(0.2), in: Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(localizedChatCopy(language, "Play video", "播放视频", "播放影片"))
                            }
                        }
                        .padding(16)
                    }
                } else if attachment.video == nil, let bytes = attachment.thumbnail, let image = UIImage(data: bytes) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel(localizedChatCopy(language, "Selected photo", "已选照片", "已選照片"))
                } else if attachment.video == nil {
                    Text(localizedChatCopy(language, "This photo could not be opened.", "无法打开这张照片。", "無法開啟這張照片。"))
                        .padding(24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(.white)
        .background { Color.black.ignoresSafeArea() }
        .onAppear {
            if let video = attachment.video { prepareVideo(video) }
        }
        .onDisappear { player?.pause() }
        .onChange(of: scenePhase) { phase in
            if phase != .active { player?.pause() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { note in
            if let item = note.object as? AVPlayerItem, player?.currentItem === item { failedVideo = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
            if let item = note.object as? AVPlayerItem, player?.currentItem === item { player?.seek(to: .zero) }
        }
        .accessibilityAction(.escape, close)
        .accessibilityIdentifier("alpha0-chat-attachment-preview")
    }

    private func prepareVideo(_ video: AlphaChatVideo) {
        let player = AVPlayer(url: video.file.url)
        player.allowsExternalPlayback = false
        failedVideo = false
        self.player = player
    }

    private func close() {
        player?.pause()
        dismiss()
    }
}

private struct AlphaChatDraftVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let view = AVPlayerViewController()
        view.allowsPictureInPicturePlayback = false
        view.player = player
        return view
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        controller.player = player
    }
}

// Text only, with the lifetime of one signed-in workspace. Never attach
// photos, recordings, files, credentials or disk storage to this object.
@MainActor
fileprivate final class AlphaComposerText: ObservableObject {
    @Published var text = ""
    private var conversationID: String?

    func bind(to id: String) {
        if let conversationID, conversationID != id { text = "" }
        conversationID = id
    }

    func clear() {
        text = ""
        conversationID = nil
    }
}

// One signed-in workspace owns one recent page. No transcript is written to disk.
// Only the server's existing, unambiguous main conversation can be prefetched.
@MainActor
final class AlphaMainChatCache: ObservableObject {
    // Cache invalidation (e.g. a newer server preview) must not discard typing.
    fileprivate let unsentText = AlphaComposerText()
    func clearDraft() { unsentText.clear() }

    fileprivate struct Ticket {
        let sessionID: String
        let page: AlphaChatPage?
        let preview: AlphaChatPage?
        let request: Task<AlphaChatPage, Error>?
    }

    private var owner: String?
    private var sessionID: String?
    private var page: AlphaChatPage?
    private var request: Task<AlphaChatPage, Error>?
    private var loadedAt: TimeInterval = 0
    private var resolvedAt: TimeInterval = 0
    private var requestedTail: String?
    private var ambiguousSession = false
    fileprivate private(set) var revision = 0
    private var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private var fresh: Bool { page != nil && now - loadedAt < 15 }

    // A push question can insert a branch card outside this chat model.
    // Revalidate a cached home preview before using it, even in the 15s window.
    fileprivate static var branchRevision = 0
    private var validatedBranchRevision = AlphaMainChatCache.branchRevision
    private func invalidateBranchPreviewIfNeeded() {
        guard validatedBranchRevision != Self.branchRevision else { return }
        validatedBranchRevision = Self.branchRevision
        reset()
    }

    deinit { request?.cancel() }

    func reset() {
        revision += 1
        request?.cancel()
        request = nil
        requestedTail = nil
        page = nil
        sessionID = nil
        owner = nil
    }

    func prime(sessionID id: String?, lastMessageID: String?, unique: Bool, token: String,
               onUnauthorized: @escaping () -> Void) {
        invalidateBranchPreviewIfNeeded()
        // The session POST chooses a canonical row even for legacy accounts
        // with duplicates. Never cache that choice after an ambiguous preview.
        ambiguousSession = id != nil && !unique
        guard unique, let id, UUID(uuidString: id) != nil, let lastMessageID, !lastMessageID.isEmpty else {
            reset()
            return
        }
        if owner == token && sessionID == id {
            if request != nil && requestedTail == lastMessageID { return }
            if fresh && page?.messages.last?.id == lastMessageID {
                resolvedAt = now
                return
            }
        }
        reset()
        owner = token
        sessionID = id
        resolvedAt = now
        requestedTail = lastMessageID
        let expected = revision
        request = Task { [weak self] in
            defer { if self?.revision == expected { self?.request = nil } }
            do {
                let result = try await AlphaChatPage.recent(sessionID: id, token: token)
                try Task.checkCancellation()
                if self?.revision == expected { self?.remember(result, sessionID: id, token: token) }
                return result
            } catch {
                if self?.revision == expected {
                    switch error {
                    case AlphaAPIError.unauthorized:
                        self?.reset()
                        onUnauthorized()
                        throw CancellationError() // The owner already handled this 401.
                    case AlphaAPIError.http(404, _), AlphaAPIError.http(403, _):
                        self?.reset()
                    default: break // A failed speculative GET must not disable a normal open.
                    }
                }
                // A memory warning or background transition can cancel a shared
                // prefetch while the conversation itself is still on screen.
                if error is CancellationError { throw AlphaAPIError.connection }
                throw error
            }
        }
    }

    fileprivate func ticket(token: String) -> Ticket? {
        invalidateBranchPreviewIfNeeded()
        guard owner == token, let sessionID, now - resolvedAt < 120 else { return nil }
        let current = fresh
        return Ticket(sessionID: sessionID, page: current ? page : nil, preview: current ? nil : page, request: request)
    }

    fileprivate func changed(sessionID: String, token: String) {
        guard owner == token, self.sessionID == sessionID else { return }
        page = nil
    }

    fileprivate func remember(_ result: AlphaChatPage, sessionID id: String, token: String) {
        // A legacy server can fall back to embedding photos. Never retain that payload.
        guard !ambiguousSession, result.messages.count <= 32, !result.needsGreeting,
              !result.messages.contains(where: { $0.imageBase64 != nil || $0.imagesBase64 != nil })
        else { page = nil; return }
        owner = token
        sessionID = id
        page = result
        resolvedAt = now
        loadedAt = resolvedAt
    }
}

@MainActor
private final class AlphaChatModel: ObservableObject {
    @Published private(set) var sessionID: String?
    private var messageRevision = 0
    @Published private(set) var messages: [AlphaChatMessage] = [] {
        didSet {
            messageRevision += 1
            if let sessionID { cache?.changed(sessionID: sessionID, token: token) }
        }
    }
    @Published private(set) var olderCursor: String?
    @Published private(set) var loading = false
    @Published private(set) var loadingOlder = false
    @Published private(set) var error: String?
    @Published private(set) var pending: AlphaChatDraft?
    @Published private(set) var retries: [AlphaRetryTurn] = []
    private var activeTurn: AlphaRetryTurn?
    @Published private(set) var deliveryID: UUID?
    private var replyDeadline: AlphaReplyDeadline?

    // Transport keepalives and SSE comments do not count as an answer.
    func stalled(_ attempt: UUID) async -> Bool {
        while deliveryID == attempt, let deadline = replyDeadline, !Task.isCancelled {
            let remaining = deadline.expires - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return true }
            do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
            catch { return false }
        }
        return false
    }

    @discardableResult
    func interruptMain(timedOut: Bool) -> Bool {
        guard let attempt = deliveryID, activeTurn != nil, let sessionID else { return false }
        finishDelivery(attempt, sessionID: sessionID)
        if timedOut {
            error = AlphaLanguage.text("等待回复超时。可以继续发送，也可以重试上一条。",
                                       "The reply timed out. Send another message or retry.")
        }
        return true
    }

    private var independentTurns: Bool {
#if NURI_PUBLIC
        false
#else
        pushID == nil
#endif
    }

    private func reconcileReplies() {
        guard let sessionID, !retries.isEmpty else { return }
        let store = AlphaRetryStore(user: userID, session: sessionID)
        let answered = retries.filter { $0.answered(in: messages) }
        guard !answered.isEmpty else { return }
        for turn in answered { try? store.remove(turn) }
        let ids = Set(answered.map(\.id))
        retries.removeAll { ids.contains($0.id) }
    }

    // One read-only reconciliation after a lost receipt. Never resubmit
    // automatically or replace a conversation that changed during this read.
    var recoveryKey: String? {
        pending == nil && !isSending ? retries.last?.id : nil
    }

    func recoverAnswer(_ key: String) async {
        guard let sessionID, key == recoveryKey else { return }
        let revision = messageRevision
        do {
            try await Task.sleep(nanoseconds: 1_200_000_000)
            try Task.checkCancellation()
            guard recoveryKey == key, revision == messageRevision else { return }
            let page = try await AlphaChatPage.recent(sessionID: sessionID, token: token)
            try Task.checkCancellation()
            guard recoveryKey == key, revision == messageRevision, self.sessionID == sessionID else { return }
            let completed = retries.filter { $0.answered(in: page.messages) }
            guard !completed.isEmpty else { return }
            merge(page.messages.filter { row in completed.contains { $0.matches(row) } })
            reconcileReplies()
            if retries.isEmpty { error = nil }
        } catch { /* Keep the original question and its manual retry. */ }
    }

    func retry(_ id: String) -> Bool {
        guard independentTurns, sessionID != nil, pending == nil, !isSending, !stopping,
              let index = retries.firstIndex(where: { $0.id == id }) else { return false }
        let turn = retries.remove(at: index)
        activeTurn = turn
        pending = turn.draft
        return true
    }

    func dismissRetry(_ turn: AlphaRetryTurn) {
        guard independentTurns, let sessionID, pending == nil, !isSending else { return }
        do {
            try AlphaRetryStore(user: userID, session: sessionID).remove(turn)
            retries.removeAll { $0.id == turn.id }
            if retries.isEmpty { error = nil }
        } catch {
            handle(error, fallback: "Could not remove the local retry.")
        }
    }

    // Preserve the original order when a new turn succeeds before a retry.
    enum Row: Identifiable {
        case message(AlphaChatMessage)
        case retry(AlphaRetryTurn)
        var id: String {
            switch self {
            case .message(let row): return row.id
            case .retry(let turn): return "retry-" + turn.id
            }
        }
    }

    var rows: [Row] {
        guard !retries.isEmpty || activeTurn != nil else { return messages.map(Row.message) }
        var result = [Row]()
        var anchored = [String: [AlphaRetryTurn]]()
        var replacements = [String: AlphaRetryTurn]()
        let knownIDs = Set(messages.map(\.id))
        for turn in retries {
            if let user = messages.first(where: { $0.role == "user" && turn.matches($0) }) {
                replacements[user.id] = turn
            } else if let anchor = turn.afterID, knownIDs.contains(anchor) {
                anchored[anchor, default: []].append(turn)
            } else {
                result.append(.retry(turn))
            }
        }
        for message in messages {
            if let turn = replacements[message.id] {
                result.append(.retry(turn))
            } else if message.role != "user" || activeTurn?.matches(message) != true {
                result.append(.message(message))
            }
            if let turns = anchored[message.id] { result.append(contentsOf: turns.map(Row.retry)) }
        }
        return result
    }

    @Published private(set) var partial = ""
    @Published private(set) var isSending = false
    @Published private(set) var savingRatings: Set<String> = []

    private let api = AlphaAPI()
    private let token: String
    private let pushID: String?
    private let pushContent: PushContentLink?
    @Published private(set) var origin: PushContentLink?
    @Published private(set) var branchTitle: String?
    private var generation: String?
    private var bufferedText = ""
    private var flushTask: Task<Void, Never>?
    @Published private(set) var stopping = false
    private let notificationSessionID: String?
    private let checkinID: String?
    private let cache: AlphaMainChatCache?
    private let onUnauthorized: () -> Void

    private let userID: String

    init(userID: String, token: String, pushID: String?, pushContent: PushContentLink?, notificationSessionID: String?,
         checkinID: String? = nil, cache: AlphaMainChatCache? = nil, onUnauthorized: @escaping () -> Void) {
        self.userID = userID
        self.cache = pushID == nil && notificationSessionID == nil ? cache : nil
        self.pushID = pushID
        self.pushContent = pushContent
        self.token = token
        self.notificationSessionID = notificationSessionID
        self.checkinID = checkinID
        self.onUnauthorized = onUnauthorized
    }

    var latestID: String? { messages.last?.id }

    func open(aiAllowed: Bool) async {
        guard !loading, sessionID == nil, !Task.isCancelled else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            if let pushID {
#if NURI_PUBLIC
                // The public API places a server-resolved card marker in the
                // parent's main chat. Open only when they submit, never on read.
                guard aiAllowed, !pushID.isEmpty, let link = pushContent, let cardID = link.mainChatCardID
                    else { throw AlphaAPIError.invalidRequest }
                let preview: AlphaChatMainPreview = try await api.get("/chat/main/preview", token: token)
                try Task.checkCancellation()
                if let id = preview.sessionID {
                    guard UUID(uuidString: id) != nil else { throw AlphaAPIError.invalidResponse }
                    if try await AlphaChatOutbox.restore(sessionID: id) != nil {
                        error = localizedChatCopy(link.locale ?? "en", "Finish your pending message in Chat first.",
                            "请先处理聊天中待发送的消息。", "請先處理聊天中待傳送的訊息。")
                        return
                    }
                }
                try Task.checkCancellation()
                let session: AlphaChatSession = try await api.send("/chat/sessions", token: token,
                                                                  body: ["card_id": cardID])
                AlphaMainChatCache.branchRevision &+= 1
                try Task.checkCancellation()
                guard UUID(uuidString: session.id) != nil else { throw AlphaAPIError.invalidResponse }
                // Prior main-chat turns must not appear as answers to this article.
                sessionID = session.id
                origin = link
                branchTitle = localizedChatCopy(link.locale ?? "en", "Nuri chat", "Nuri 聊天")
#else
                let info: PushBranchHistory
                if let pushContent {
                    guard aiAllowed else { return }
                    info = try await api.send("/chat/push-branches", token: token, body: pushContent.parameters)
                } else {
                    guard UUID(uuidString: pushID) != nil else { throw AlphaAPIError.invalidRequest }
                    info = try await api.get("/chat/push-branches/" + pushID, token: token)
                }
                try Task.checkCancellation()
                // A reused branch can point to a previous revision of this item.
                // Reject it before reading or clearing the local outbox.
                guard UUID(uuidString: info.id) != nil, let resolved = info.resolvedReference,
                      pushContent != nil || info.id == pushID else { throw AlphaAPIError.invalidResponse }
                if let pushContent, !pushContent.accepts(resolved) {
                    throw AlphaChatFailure.server(localizedChatCopy(pushContent.locale ?? "en",
                        "This conversation belongs to a different edition. Return to the article to check for updates.",
                        "对话与当前文章版本不一致，请返回文章查看更新。",
                        "對話與目前文章版本不一致，請返回文章查看更新。"))
                }
                let draft = try AlphaChatOutbox.read(sessionID: info.id)
                let existing = info.messages.first { $0.client_message_id != nil && $0.client_message_id == draft?.clientMessageID }
                if existing?.state == "complete" || existing?.state == "stopped" {
                    try AlphaChatOutbox.remove(sessionID: info.id)
                } else { pending = draft }
                sessionID = info.id
                origin = resolved
                branchTitle = info.title
                messages = info.messages.filter { $0.client_message_id == nil || $0.client_message_id != pending?.clientMessageID }
                olderCursor = info.next_cursor
#endif
                return
            }
            if aiAllowed, notificationSessionID == nil, let checkinID,
               checkinID.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil {
                // Show the editor on the tap, but wait for the server to insert this
                // check-in before reading its history. It must never be prefetched.
                cache?.reset()
                let revision = cache?.revision
                if let id = try await openCheckin(checkinID) {
                    try Task.checkCancellation()
                    _ = try await openMain(sessionID: id, warm: nil, revision: revision)
                    return
                }
            }
            if aiAllowed, let ticket = cache?.ticket(token: token) {
                // A slightly older page is read-only until revalidated. Never expose
                // the send path against a stale ID or change a draft the user started.
                if let preview = ticket.preview { messages = preview.messages }
                do {
                    if try await openMain(sessionID: ticket.sessionID, warm: ticket, revision: cache?.revision) { return }
                } catch AlphaAPIError.http(404, _) {
                    // Only the optional home hint may be resolved again. Never redirect a notification.
                }
                try Task.checkCancellation()
                messages = []
                cache?.reset()
            }
            let revision = aiAllowed ? cache?.revision : nil
            let selectedID: String
            if let notificationSessionID {
                selectedID = notificationSessionID
            } else if aiAllowed {
                let session: AlphaChatSession = try await api.send("/chat/sessions", token: token, body: EmptyChatBody())
                selectedID = session.id
            } else {
                let preview: AlphaChatMainPreview = try await api.get("/chat/main/preview", token: token)
                guard let sessionID = preview.sessionID else { return }
                selectedID = sessionID
            }
            try Task.checkCancellation()
            _ = try await openMain(sessionID: selectedID, warm: nil, revision: revision)
        } catch {
            if sessionID == nil, !messages.isEmpty { messages = [] }
            handle(error, fallback: "Could not open this conversation. Please retry.")
        }
    }

    private func openCheckin(_ id: String) async throws -> String? {
        do {
            let result: AlphaChatMainPreview = try await api.send("/chat/main/checkin/\(id)/open", token: token, body: EmptyChatBody())
            return result.sessionID.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        } catch AlphaAPIError.unauthorized {
            throw AlphaAPIError.unauthorized
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            return nil // Expired check-ins still open the normal conversation.
        }
    }

    private func openMain(sessionID id: String, warm: AlphaMainChatCache.Ticket?, revision: Int?) async throws -> Bool {
        guard UUID(uuidString: id) != nil else { throw AlphaAPIError.invalidRequest }
        let recover = independentTurns
        let store = AlphaRetryStore(user: userID, session: id)
        async let restored: [AlphaRetryTurn] = recover ? await store.restore() : []
        let page: AlphaChatPage
        if let cached = warm?.page {
            page = cached
        } else if let request = warm?.request {
            do {
                page = try await request.value
            } catch AlphaAPIError.connection where request.isCancelled {
                try Task.checkCancellation()
                // The view still needs the page, but the reset cache must stay empty.
                page = try await AlphaChatPage.recent(sessionID: id, token: token)
            }
        } else {
            page = try await AlphaChatPage.recent(sessionID: id, token: token)
        }
        try Task.checkCancellation()
        // Preserve the server's repair path for an interrupted first greeting.
        if warm != nil && page.needsGreeting { return false }
        let saved = await restored
        if !recover { pending = try await AlphaChatOutbox.restore(sessionID: id) }
        try Task.checkCancellation()
        retries = saved.map { turn in
            // The legacy slot has no anchor. Put it after the last visible
            // message, unless the corresponding user row is already present.
            var anchored = turn
            if anchored.legacy == true { anchored.afterID = page.messages.last?.id }
            return anchored
        }
        messages = page.messages
        olderCursor = page.nextCursor
        sessionID = id
        reconcileReplies()
        if let revision, cache?.revision == revision, warm?.page == nil, warm?.request == nil {
            cache?.remember(page, sessionID: id, token: token)
        }
        return true
    }

    // Only a turn started on another device lacks a local stream or outbox.
    // Keep the key stable while refreshing but change it on retry or navigation.
    var remoteBranchTurn: String? {
        guard pushID != nil, let sessionID, pending == nil, !isSending, !stopping,
              let turn = messages.last, turn.role == "user", turn.state == "generating" else { return nil }
        return sessionID + ":" + turn.id + ":" + (turn.generation_id ?? "")
    }

    func followRemoteTurn(_ turn: String) async {
        // The server marks abandoned generations failed after its 180 s lease.
        let deadline = ProcessInfo.processInfo.systemUptime + 190
        var delay: UInt64 = 1
        while !Task.isCancelled, remoteBranchTurn == turn {
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            guard !Task.isCancelled, remoteBranchTurn == turn,
                  ProcessInfo.processInfo.systemUptime < deadline else { return }
            await refresh()
            delay = min(delay * 2, 8)
        }
    }

    func refresh() async {
#if NURI_PUBLIC
        // A reading thread displays only the current in-page turns. All
        // persisted turns remain available through the regular chat tab.
        guard pushID == nil else { return }
#endif
        guard let sessionID, !isSending, !stopping, !loading, !loadingOlder else { return }
        let previousDraft = pending?.clientMessageID
        let previousMessages = messageRevision
        loading = true
        error = nil
        defer { loading = false }
        do {
            let page = try await history(sessionID: sessionID, cursor: nil)
            try Task.checkCancellation()
            guard !isSending, !stopping, previousDraft == pending?.clientMessageID,
                  previousMessages == messageRevision else { return }
            if pushID != nil, let draft = pending {
                let completed = page.messages.contains { $0.client_message_id == draft.clientMessageID &&
                    ($0.state == "complete" || $0.state == "stopped") }
                guard completed else { return }
                try AlphaChatOutbox.remove(sessionID: sessionID)
                pending = nil
            }
            let refreshedIDs = Set(page.messages.map(\.id))
            if let existingMatch = messages.firstIndex(where: { refreshedIDs.contains($0.id) }) {
                let older = messages.prefix(existingMatch).filter { $0.transition?.kind != "memory_context" }
                messages = older + page.messages
                if older.isEmpty { olderCursor = page.nextCursor }
            } else {
                messages = page.messages
                olderCursor = page.nextCursor
            }
            reconcileReplies()
        } catch {
            handle(error, fallback: "Could not refresh the conversation.")
        }
    }

    func loadOlder() async {
        guard let sessionID, let cursor = olderCursor, !loadingOlder, !loading else { return }
        loadingOlder = true
        error = nil
        defer { loadingOlder = false }
        do {
            let page = try await history(sessionID: sessionID, cursor: cursor)
            try Task.checkCancellation()
            let existing = Set(messages.map(\.id))
            messages = page.messages.filter { !existing.contains($0.id) } + messages
            olderCursor = page.nextCursor
            reconcileReplies()
        } catch {
            handle(error, fallback: "Could not load earlier messages.")
        }
    }

    func prepare(text: String, photos: [String], locale: Locale) -> Bool {
        guard let sessionID, pending == nil else { return false }
        guard let draft = AlphaChatDraft(text: text, photos: photos, locale: locale) else { return false }
        do {
            if independentTurns {
                let turn = AlphaRetryTurn(draft, session: sessionID, afterID: messages.last?.id)
                try AlphaRetryStore(user: userID, session: sessionID).save(turn)
                activeTurn = turn
            } else {
                try AlphaChatOutbox.save(draft, sessionID: sessionID)
            }
            pending = draft
            return true
        } catch {
            handle(error, fallback: "Could not save this draft securely. Your text is still in the input field.")
            return false
        }
    }

    func retryBranch(_ message: AlphaChatMessage, locale: Locale) -> Bool {
        guard let sessionID, pushID != nil, pending == nil, !isSending, !stopping,
              let clientID = message.client_message_id, message.role == "user",
              let last = messages.last, last.id == message.id,
              var draft = AlphaChatDraft(text: message.text ?? "", photos: [], locale: locale) else { return false }
        draft.clientMessageID = clientID
        draft.reuse_image = message.hasPhotos
        do {
            try AlphaChatOutbox.save(draft, sessionID: sessionID)
            messages.removeLast()
            pending = draft
            return true
        } catch {
            handle(error, fallback: "Could not retry this message.")
            return false
        }
    }

    func takeBackQuestion(_ id: String) -> Bool {
        guard pushID != nil, let sessionID, !isSending, !stopping, pending?.clientMessageID == id else { return false }
        do {
            try AlphaChatOutbox.remove(sessionID: sessionID)
            pending = nil
            error = nil
            return true
        } catch {
            handle(error, fallback: "Could not restore this draft.")
            return false
        }
    }

#if !NURI_PUBLIC
    func stop() {
        guard pushID != nil, let generation, let sessionID, let pending, !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            do {
                let result: PushStopResponse = try await api.send("/chat/push-branches/" + sessionID + "/stop", token: token,
                    body: ["client_message_id": pending.clientMessageID, "generation_id": generation])
                guard self.pending?.clientMessageID == pending.clientMessageID else { return }
                let history = try await history(sessionID: sessionID, cursor: nil)
                guard self.pending?.clientMessageID == pending.clientMessageID,
                      history.messages.contains(where: { result.confirmed($0, id: pending.clientMessageID, generation: generation) }) else {
                    throw AlphaAPIError.invalidResponse
                }
                try AlphaChatOutbox.remove(sessionID: sessionID)
                self.pending = nil
                merge(history.messages)
                error = nil
            } catch { handle(error, fallback: "Could not confirm stop.") }
        }
    }

#endif
    // Keep the first token immediate. Coalesce bursts of subsequent tokens so
    // a Markdown parse and scroll are not performed once per network event.
    private func receive(_ delta: String) {
        guard !delta.isEmpty, !stopping else { return }
        if deliveryID != nil, !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            replyDeadline?.progress(at: ProcessInfo.processInfo.systemUptime)
        }
        if pushID != nil || partial.isEmpty {
            partial += delta
            return
        }
        bufferedText += delta
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 33_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            self.partial += self.bufferedText
            self.bufferedText.removeAll(keepingCapacity: true)
        }
    }

#if !NURI_PUBLIC
    @Published private(set) var remoteProductImagesAllowed = false

    var hasRemoteProductImages: Bool {
        pushID == nil && messages.contains {
            $0.role == "ai" && $0.comparison?.offers.contains(where: { $0.remoteThumbnail != nil }) == true
        }
    }

    private var privacyRevision = 0
    private var submittingPrivacyRevision: Int?

    // Sending and reopening history can overlap. A late response may never
    // override a newer denial or a consent change.
    private func allowsProducts(aiAllowed: Bool, sending: Bool = false) async -> Bool {
        guard !Task.isCancelled else { return false }
        privacyRevision &+= 1
        let revision = privacyRevision
        if sending { submittingPrivacyRevision = revision }
        defer {
            if submittingPrivacyRevision == revision { submittingPrivacyRevision = nil }
        }
        let consent = Alpha0Style.consentKey(userID)
        guard aiAllowed, !userID.isEmpty, UserDefaults.standard.bool(forKey: consent) else {
            remoteProductImagesAllowed = false
            return false
        }
        let privacy = try? await api.productPrivacy(token: token)
        guard revision == privacyRevision, !Task.isCancelled else { return false }
        let allowed = privacy?.permitsResearch == true && UserDefaults.standard.bool(forKey: consent)
        remoteProductImagesAllowed = allowed
        return allowed
    }

    func endProductImages() {
        privacyRevision &+= 1
        remoteProductImagesAllowed = false
    }

    func refreshProductImages(aiAllowed: Bool) async {
        guard !Task.isCancelled else { return }
        if !aiAllowed {
            endProductImages()
        } else if hasRemoteProductImages && submittingPrivacyRevision != privacyRevision {
            // A concurrent history refresh must not cancel the send's consent check.
            // That same check also updates the image policy for the visible messages.
            _ = await allowsProducts(aiAllowed: true)
        }
    }
#endif

    func deliver(aiAllowed: Bool) async {
        guard let sessionID, var pending, !isSending, !stopping else { return }
        let attempt = independentTurns ? UUID() : nil
        deliveryID = attempt
        if attempt != nil { replyDeadline = AlphaReplyDeadline(start: ProcessInfo.processInfo.systemUptime) }
        defer { finishDelivery(attempt, sessionID: sessionID) }
        guard aiAllowed, !Task.isCancelled else { return }
#if !NURI_PUBLIC
        if pushID != nil {
            generation = UUID().uuidString.lowercased()
            pending.generation_id = generation
        }
#endif
        isSending = true
        partial = ""
        error = nil
        defer { if pushContent != nil { AlphaMainChatCache.branchRevision &+= 1 } }
        do {
            let path = try messagePath(sessionID: sessionID)
#if NURI_PUBLIC
            let plainMain = false
#else
            let plainMain = pushID == nil && notificationSessionID == nil && checkinID == nil
                && pending.inputMethod == "typed" && pending.imageBase64 == nil && pending.reuse_image != true
                && !pending.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
#endif
            func submission() async throws -> AlphaChatSubmission {
                var compare = false
#if !NURI_PUBLIC
                if plainMain {
                    compare = await allowsProducts(aiAllowed: aiAllowed, sending: true)
                }
#endif
                try Task.checkCancellation()
                guard deliveryID == attempt else { throw CancellationError() }
                return AlphaChatSubmission(draft: pending, compare: compare)
            }
            let result: AlphaChatSSE.Result
            do {
                let stream = try await api.stream(path + "/stream", token: token, body: try await submission(),
                                                  accepting: "text/event-stream", allowJSON: plainMain)
                if stream.isJSON {
                    result = try await AlphaChatSSE.json(stream.bytes)
                } else {
                    result = try await AlphaChatSSE.read(stream.bytes, finishOnDone: independentTurns) { [weak self] delta in
                        if let self, !Task.isCancelled, self.deliveryID == attempt { self.receive(delta) }
                    }
                }
            } catch AlphaAPIError.http(let status, _) where plainMain && [405, 406, 415, 501].contains(status) {
                // Only explicit rejection of streaming warrants a second request.
                // Reuse the turn ID and check permission again before plain HTTP.
                result = try await api.send(path, token: token, timeout: 120, body: try await submission())
            }
            guard deliveryID == attempt else { return }
            if let turn = activeTurn {
                guard turn.accepts(user: result.userMessage, replies: result.aiMessages)
                    else { throw AlphaChatFailure.malformedResponse }
                activeTurn = nil
                try? AlphaRetryStore(user: userID, session: sessionID).remove(turn)
            } else {
                try Task.checkCancellation()
            }
            messages.removeAll { $0.transition?.kind == "memory_context" }
            merge([result.userMessage] + result.aiMessages)
            if !independentTurns { try AlphaChatOutbox.remove(sessionID: sessionID) }
            self.pending = nil
        } catch {
            if deliveryID == attempt, !stopping {
                let fallback = independentTurns
                    ? AlphaLanguage.text("暂时没收到回复。你可以重试，也可以发送新消息。",
                                         "No reply received. Retry or send a new message.")
                    : "Could not confirm the reply. Retry this message to continue the same turn."
                handle(error, fallback: fallback)
            }
        }
    }

    private func finishDelivery(_ attempt: UUID?, sessionID: String) {
        // Stop releases the UI synchronously. A late callback (including a
        // retry with the same client ID) cannot release a newer attempt.
        guard deliveryID == attempt else { return }
        deliveryID = nil
        replyDeadline = nil
        flushTask?.cancel()
        flushTask = nil
        bufferedText = ""
        isSending = false
        generation = nil
        partial = ""
        guard let turn = activeTurn else { return }
        activeTurn = nil
        pending = nil
        if turn.answered(in: messages) {
            try? AlphaRetryStore(user: userID, session: sessionID).remove(turn)
        } else {
            retries.append(turn)
            retries.sort { $0.created < $1.created }
        }
    }

#if !NURI_PUBLIC
    // "clear" is a write-only branch command, not a stored chat rating.
    // Keep it out of AlphaChatRating and the main chat's request contract.
    func setBranchDislike(_ message: AlphaChatMessage, session: String, selected: Bool) async {
        guard pushID != nil, sessionID == session, !savingRatings.contains(message.id),
              let current = messages.first(where: { $0.id == message.id && $0.role == "ai" }),
              current.feedbackRating == message.feedbackRating,
              selected == (current.feedbackRating != .dislike) else { return }
        savingRatings.insert(message.id)
        defer { savingRatings.remove(message.id) }
        error = nil
        do {
            let path = try messagePath(sessionID: session, messageID: message.id) + "/feedback"
            let command = selected ? "dislike" : "clear"
            let result: PushBranchRatingReceipt = try await api.send(path, method: "PUT", token: token,
                                                                     body: ["rating": command])
            guard sessionID == session else { return }
            guard result.message_id == message.id, result.rating == command else { throw AlphaAPIError.invalidResponse }
            if let index = messages.firstIndex(where: { $0.id == message.id && $0.role == "ai" }) {
                messages[index].feedbackRating = selected ? .dislike : nil
            }
        } catch AlphaAPIError.http(409, _) {
            // A newer rating may have won on another device. Never retry this
            // clear as a blind update. Read back the owned branch instead.
            guard sessionID == session else { return }
            do {
                try await reloadBranchRating(message.id, session: session)
            } catch {
                guard sessionID == session else { return }
                handle(error, fallback: "Could not refresh your feedback. Please retry.")
            }
        } catch {
            guard sessionID == session else { return }
            handle(error, fallback: "Could not save your feedback. Please retry.")
        }
    }

    private func reloadBranchRating(_ messageID: String, session: String) async throws {
        // A conflict can concern an older, paginated reply, even during an
        // active generation. Reconcile just that row, not the draft or scroll.
        var cursor: String?
        var remaining = messages.count + 1
        while sessionID == session && remaining > 0 {
            let page = try await history(sessionID: session, cursor: cursor)
            guard sessionID == session else { return }
            if let item = page.messages.first(where: { $0.id == messageID && $0.role == "ai" }) {
                if let index = messages.firstIndex(where: { $0.id == messageID && $0.role == "ai" }) {
                    messages[index].feedbackRating = item.feedbackRating
                }
                return
            }
            guard let next = page.nextCursor, next != cursor, !page.messages.isEmpty else { break }
            cursor = next
            remaining -= page.messages.count
        }
        throw AlphaAPIError.invalidResponse
    }

#endif
    func rate(_ message: AlphaChatMessage, rating: AlphaChatRating) async {
        guard let sessionID, !savingRatings.contains(message.id), message.feedbackRating != rating else { return }
        savingRatings.insert(message.id)
        defer { savingRatings.remove(message.id) }
        error = nil
        do {
            let path = try messagePath(sessionID: sessionID, messageID: message.id) + "/feedback"
            let response: AlphaChatFeedback = try await api.send(path, method: "PUT", token: token, body: AlphaChatFeedback(rating: rating))
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index].feedbackRating = response.rating
            }
        } catch {
            handle(error, fallback: "Could not save your feedback. Please retry.")
        }
    }

    func report(_ message: AlphaChatMessage, reason: AlphaChatReportReason, note: String) async throws {
        guard let sessionID else { throw AlphaChatFailure.malformedResponse }
        do {
            let path = try messagePath(sessionID: sessionID, messageID: message.id) + "/report"
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let result: AlphaChatReportResult = try await api.send(path, token: token,
                body: AlphaChatReportRequest(reason: reason, note: trimmed.isEmpty ? nil : trimmed))
            guard result.reported else { throw AlphaChatFailure.malformedResponse }
            if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index].reported = true }
        } catch {
            recoverIfUnauthorized(error)
            throw error
        }
    }

#if !NURI_PUBLIC
    // Both chat routes resolve an existing reply by ID. Never submit text from
    // the bubble or replace a failing segment with a different speaker.
    func readAudio(_ message: AlphaChatMessage, grant: AlphaVoiceGrant,
                   play: @MainActor (Data) async throws -> Void) async throws {
        guard let sessionID, message.role == "ai", message.text?.isEmpty == false else {
            throw AlphaChatFailure.malformedResponse
        }
        let path = try messagePath(sessionID: sessionID, messageID: message.id)
        @MainActor func checkOwner() throws {
            try Task.checkCancellation()
            try grant.validate(token: token)
            guard self.sessionID == sessionID,
                  messages.contains(where: { $0.id == message.id && $0.role == "ai" && $0.text == message.text })
            else { throw CancellationError() }
        }
        for part in 0...120 {
            try checkOwner()
            let reply: AlphaChatReplyAudio = try await api.voiceReply(
                path: path + "/audio?part=\(part)&voice=\(grant.voice.rawValue)", token: token, grant: grant)
            try checkOwner()
            guard part < 120 || !reply.hasMore else { throw AlphaChatFailure.malformedResponse }
            try await play(reply.checkedWAV(for: grant.voice))
            if !reply.hasMore { return }
        }
    }
#endif
    func transcribe(_ audio: Data, locale: Locale) async throws -> String {
        let submittedLocale = String(locale.identifier.replacingOccurrences(of: "_", with: "-").prefix(32))
        let result: AlphaChatTranscription = try await api.send("/chat/transcribe", token: token, body:
            AlphaChatTranscribeRequest(audioBase64: "data:audio/mp4;base64," + audio.base64EncodedString(), locale: submittedLocale))
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func photoThumbnails(_ message: AlphaChatMessage) async throws -> [String?] {
        let inline = message.imagesBase64 ?? message.imageBase64.map { [$0] } ?? []
        guard let sessionID, message.imageAvailable == true else { return inline.map(Optional.some) }
        let path = try messagePath(sessionID: sessionID, messageID: message.id) + "/photos"
        let result: AlphaChatPhotoThumbnails = try await api.get(path, token: token)
        return result.thumbnails
    }

    func photo(_ message: AlphaChatMessage, index: Int) async throws -> String {
        if message.imageAvailable != true,
           let inline = message.imagesBase64 ?? message.imageBase64.map({ [$0] }), inline.indices.contains(index) {
            return inline[index]
        }
        guard let sessionID else { throw AlphaChatFailure.malformedResponse }
        let path = try messagePath(sessionID: sessionID, messageID: message.id) + "/photos?index=\(index)"
        let result: AlphaChatPhotoResponse = try await api.get(path, token: token)
        return result.photo
    }

    func mergeSavedVoice(_ incoming: [AlphaSavedVoiceMessage]) {
        let messages = incoming.compactMap(AlphaChatMessage.init(savedVoice:))
        guard !messages.isEmpty else { return }
        self.messages.removeAll { $0.transition?.kind == "memory_context" }
        merge(messages)
    }

    func recoverIfUnauthorized(_ error: Error) {
        if let failure = error as? AlphaAPIError, case .unauthorized = failure { onUnauthorized() }
    }

    private func history(sessionID: String, cursor: String?) async throws -> AlphaChatPage {
        guard UUID(uuidString: sessionID) != nil else { throw AlphaAPIError.invalidRequest }
        if pushID == nil && cursor == nil {
            return try await AlphaChatPage.recent(sessionID: sessionID, token: token)
        }
#if NURI_PUBLIC
        var path = try messagePath(sessionID: sessionID) + "?page_size=50&defer_images=true"
#else
        var path = pushID != nil ? "/chat/push-branches/\(sessionID)" : try messagePath(sessionID: sessionID) + "?page_size=50&defer_images=true"
#endif
        if let cursor {
            guard !cursor.isEmpty, cursor.utf8.allSatisfy({ byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
            }) else { throw AlphaChatFailure.malformedResponse }
            path += pushID != nil ? "?before=\(cursor)" : "&history_cursor=\(cursor)"
        }
        return try await api.get(path, token: token)
    }

    private func messagePath(sessionID: String, messageID: String? = nil) throws -> String {
        guard UUID(uuidString: sessionID) != nil else { throw AlphaChatFailure.malformedResponse }
#if NURI_PUBLIC
        let base = "/chat/sessions/\(sessionID)/messages"
#else
        let base = pushID != nil ? "/chat/push-branches/\(sessionID)/messages" : "/chat/sessions/\(sessionID)/messages"
#endif
        guard let messageID else { return base }
        guard UUID(uuidString: messageID) != nil else { throw AlphaChatFailure.malformedResponse }
        return base + "/" + messageID
    }

    private func merge(_ incoming: [AlphaChatMessage]) {
        for message in incoming {
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                var replacement = message
                replacement.feedbackRating = replacement.feedbackRating ?? messages[index].feedbackRating
                replacement.reported = replacement.reported ?? messages[index].reported
                messages[index] = replacement
            } else {
                messages.append(message)
            }
        }
    }

    private func handle(_ failure: Error, fallback: String) {
        if Task.isCancelled || failure is CancellationError { return }
        if let apiError = failure as? AlphaAPIError {
            if case .unauthorized = apiError {
                cache?.reset()
                onUnauthorized()
                return
            }
            error = apiError.errorDescription ?? fallback
        } else if case AlphaChatFailure.server(let message) = failure {
            error = message
        } else {
            error = fallback
        }
    }
}

private struct PushBranchHistory: Decodable {
    let id, title: String
    let messages: [AlphaChatMessage]
    let reference: PushContentLink
    let content_id, origin_version: String?
    let next_cursor: String?

    var resolvedReference: PushContentLink? {
        guard reference.validEdition else { return nil }
        if content_id == nil && origin_version == nil { return reference }
        guard let edition = PushEdition(content_id, origin_version),
              reference.edition == nil || reference.edition == edition else { return nil }
        var resolved = reference
        resolved.content_id = edition.id
        resolved.content_version = edition.version
        return resolved
    }
}
private struct PushStopResponse: Decodable {
    let stopped: Bool
    func confirmed(_ message: AlphaChatMessage, id: String, generation: String) -> Bool {
        guard message.role == "user", message.client_message_id == id,
              message.generation_id == generation, let state = message.state else { return false }
        // The server may have finished, or cancelled on disconnect, before /stop arrived.
        return stopped ? state == "stopped" : ["complete", "stopped", "failed"].contains(state)
    }
}
private struct EmptyChatBody: Codable {}
private struct AlphaChatSession: Decodable { let id: String }
private struct AlphaChatMainPreview: Decodable {
    let sessionID: String?

    enum CodingKeys: String, CodingKey { case sessionID = "session_id" }
}

private struct AlphaChatPage: Decodable {
    let messages: [AlphaChatMessage]
    let nextCursor: String?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try values.decode([AlphaChatMessage].self, forKey: .messages)
        var seen = Set<String>()
        messages = rows.filter { seen.insert($0.id).inserted }
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
    }

    var needsGreeting: Bool {
        nextCursor == nil && messages.allSatisfy { $0.transition?.kind == "memory_context" }
    }

    static func recent(sessionID: String, token: String) async throws -> AlphaChatPage {
        guard UUID(uuidString: sessionID) != nil else { throw AlphaAPIError.invalidRequest }
        return try await AlphaAPI().get("/chat/sessions/\(sessionID)/messages?page_size=16&defer_images=true", token: token)
    }

    enum CodingKeys: String, CodingKey {
        case messages
        case nextCursor = "next_cursor"
    }
}

private struct AlphaChatMessage: Decodable, Identifiable {
    struct Transition: Decodable {
        struct Item: Decodable { let text: String }
        struct Resource: Decodable {
            let headline: String?
            let title: String?
        }
        let kind: String?
        let title: String?
        let branch_id: String?
        let notice: String?
        let items: [Item]?
        let post: Resource?
        let video: Resource?

        var label: String? { post?.headline ?? post?.title ?? video?.title ?? title }
    }

    let id: String
    let role: String
    let text: String?
    let transition: Transition?
#if !NURI_PUBLIC
    private(set) var comparison: AlphaProductComparison?
#endif
    let imageAvailable: Bool?
    let imageBase64: String?
    let imagesBase64: [String]?
    var feedbackRating: AlphaChatRating?
    var reported: Bool?
    var client_message_id: String?
    var generation_id: String?
    var state: String?

    var isDeliveredAnswer: Bool {
        role == "ai" && (state == nil || state == "complete") &&
            (text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || transition != nil || hasPhotos)
    }

    var isSupportedBranch: Bool {
#if NURI_PUBLIC
        return false
#else
        return transition?.kind == "push_branch"
#endif
    }

    var hasPhotos: Bool { imageAvailable == true || imageBase64?.isEmpty == false || imagesBase64?.isEmpty == false }

    enum CodingKeys: String, CodingKey {
        case id, role, text, transition, reported, client_message_id, generation_id, state, has_image
        case imageAvailable = "image_available"
        case imageBase64 = "image_base64"
        case imagesBase64 = "images_base64"
        case feedbackRating = "feedback_rating"
    }

    init?(savedVoice item: AlphaSavedVoiceMessage) {
        guard UUID(uuidString: item.id) != nil, item.role == "user" || item.role == "ai",
              !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        id = item.id
        role = item.role
        text = item.text
        transition = nil
        imageAvailable = nil
        imageBase64 = nil
        imagesBase64 = nil
        feedbackRating = nil
        reported = nil
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        role = try values.decode(String.self, forKey: .role)
        text = try values.decodeIfPresent(String.self, forKey: .text)
        transition = try? values.decode(Transition.self, forKey: .transition)
#if !NURI_PUBLIC
        if role == "ai", transition?.kind == "product_comparison" {
            comparison = try? values.decode(AlphaProductComparison.self, forKey: .transition)
        }
#endif
        client_message_id = try? values.decode(String.self, forKey: .client_message_id)
        generation_id = try? values.decode(String.self, forKey: .generation_id)
        state = try? values.decode(String.self, forKey: .state)
        imageAvailable = (try? values.decode(Bool.self, forKey: .imageAvailable)) ?? (try? values.decode(Bool.self, forKey: .has_image))
        imageBase64 = try? values.decode(String.self, forKey: .imageBase64)
        imagesBase64 = try? values.decode([String].self, forKey: .imagesBase64)
        feedbackRating = try? values.decode(AlphaChatRating.self, forKey: .feedbackRating)
        reported = try? values.decode(Bool.self, forKey: .reported)
    }
}

private enum AlphaChatRating: String, Codable {
    case like, dislike

    var imageName: String { self == .like ? "AlphaChatLike" : "AlphaChatDislike" }
}

private struct PushBranchRatingReceipt: Decodable { let message_id, rating: String }
private struct AlphaChatFeedback: Codable { let rating: AlphaChatRating }
private struct AlphaChatPhotoThumbnails: Decodable { let thumbnails: [String?] }
private struct AlphaChatPhotoResponse: Decodable { let photo: String }

private struct AlphaChatSubmission: Encodable {
    let draft: AlphaChatDraft
    let compare: Bool
    private enum Key: String, CodingKey { case compare_products }

    func encode(to encoder: Encoder) throws {
        try draft.encode(to: encoder)
        if compare {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(true, forKey: .compare_products)
        }
    }
}

private struct AlphaChatDraft: Codable {
    static func validQuestion(_ text: String) -> Bool { text.unicodeScalars.count <= 6_000 }
    struct ClientContext: Codable {
        let timezone: String
        let utcOffsetMinutes: Int
        let locale: String
        let localDatetime: String

        enum CodingKeys: String, CodingKey {
            case timezone, locale
            case utcOffsetMinutes = "utc_offset_minutes"
            case localDatetime = "local_datetime"
        }
    }

    let text: String
    var generation_id: String?
    var clientMessageID: String
    var reuse_image: Bool?
    let clientContext: ClientContext
    let inputMethod: String
    let imageBase64: String?

    var photos: [String] {
        guard let imageBase64 else { return [] }
        if imageBase64.hasPrefix("[") {
            return (try? JSONDecoder().decode([String].self, from: Data(imageBase64.utf8))) ?? []
        }
        return [imageBase64]
    }

    enum CodingKeys: String, CodingKey {
        case text
        case imageBase64 = "image_base64"
        case generation_id, reuse_image
        case clientMessageID = "client_message_id"
        case clientContext = "client_context"
        case inputMethod = "input_method"
    }

    init?(text: String, photos: [String], locale: Locale) {
        guard photos.count <= 10 else { return nil }
        if photos.isEmpty {
            imageBase64 = nil
        } else if photos.count == 1 {
            imageBase64 = photos[0]
        } else {
            guard let batch = try? JSONEncoder().encode(photos),
                  let json = String(data: batch, encoding: .utf8) else { return nil }
            imageBase64 = json
        }
        let now = Date()
        let timeZone = TimeZone.current
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        self.text = text
        clientMessageID = "client-\(UUID().uuidString.lowercased())"
        clientContext = ClientContext(timezone: timeZone.identifier,
                                      utcOffsetMinutes: timeZone.secondsFromGMT(for: now) / 60,
                                      locale: String(locale.identifier.replacingOccurrences(of: "_", with: "-").prefix(32)),
                                      localDatetime: formatter.string(from: now))
        inputMethod = "typed"
    }
}

private enum AlphaChatOutbox {
    // Keychain and protected-file I/O must not block the main actor or a keyboard frame.
    static func restore(sessionID: String) async throws -> AlphaChatDraft? {
        try Task.checkCancellation()
        return try read(sessionID: sessionID)
    }

    static func read(sessionID: String) throws -> AlphaChatDraft? {
        var query = query(for: sessionID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            let file = try protectedFile(sessionID: sessionID)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            return try JSONDecoder().decode(AlphaChatDraft.self, from: Data(contentsOf: file))
        }
        guard status == errSecSuccess, let data = item as? Data else { throw AlphaChatFailure.outboxUnavailable }
        return try JSONDecoder().decode(AlphaChatDraft.self, from: data)
    }

    static func save(_ draft: AlphaChatDraft, sessionID: String) throws {
        var newItem = query(for: sessionID)
        let data = try JSONEncoder().encode(draft)
#if NURI_PUBLIC
        // Reading and main chat share this protected outbox. Never overwrite
        // a pending question, including a photo stored outside the Keychain.
        guard try read(sessionID: sessionID) == nil else { throw AlphaChatFailure.outboxUnavailable }
#endif
        if data.count > 8192 {
            // Photos and long multibyte questions can exceed Keychain limits. Keep those in the
            // private container with device-unlock protection and no backup.
            let file = try protectedFile(sessionID: sessionID)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            return
        }
        newItem[kSecValueData as String] = data
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess else { throw AlphaChatFailure.outboxUnavailable }
    }

    static func remove(sessionID: String) throws {
        let status = SecItemDelete(query(for: sessionID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AlphaChatFailure.outboxUnavailable }
        let file = try protectedFile(sessionID: sessionID)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    static func protectedFile(sessionID: String) throws -> URL {
        guard let id = UUID(uuidString: sessionID) else { throw AlphaChatFailure.outboxUnavailable }
        var directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("nuri-chat-outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete])
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        }
        return directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    private static func query(for sessionID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(AlphaPush.bundleID).chat-outbox",
         kSecAttrAccount as String: sessionID]
    }
}

// An interrupted main turn is a retry option, never an active send. Keep the
// original payload and idempotency key even when a later question succeeds.
private struct AlphaRetryTurn: Codable, Identifiable {
    let draft: AlphaChatDraft
    var afterID: String?
    var legacy: Bool?
    let created: Date
    let userMessageID: String
    let replyID: String
    var id: String { draft.clientMessageID }

    init(_ draft: AlphaChatDraft, session: String, afterID: String?) {
        self.draft = draft
        self.afterID = afterID
        created = Date()
        let user = Self.urlID("nuri:user-message:\(session.lowercased()):\(draft.clientMessageID)")
        userMessageID = user
        replyID = Self.urlID("nuri:ai-reply:\(session.lowercased()):\(user)")
    }

    // Main history can omit client_message_id. Match the backend UUIDv5
    // identifiers, never a similar question or the next unrelated answer.
    private static func urlID(_ value: String) -> String {
        var namespace = UUID(uuidString: "6ba7b811-9dad-11d1-80b4-00c04fd430c8")!.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(contentsOf: value.utf8)
        var b = Array(Insecure.SHA1.hash(data: input).prefix(16))
        b[6] = (b[6] & 0x0f) | 0x50
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString.lowercased()
    }

    func matches(_ message: AlphaChatMessage) -> Bool {
        if let clientID = message.client_message_id { return clientID == id }
        return message.id.lowercased() == (message.role == "ai" ? replyID : userMessageID)
    }

    func accepts(user: AlphaChatMessage, replies: [AlphaChatMessage]) -> Bool {
        let rows = [user] + replies
        return user.role == "user" && replies.contains(where: \.isDeliveredAnswer)
            && rows.allSatisfy { $0.client_message_id == nil || $0.client_message_id == id }
    }

    func answered(in rows: [AlphaChatMessage]) -> Bool {
        rows.contains { $0.isDeliveredAnswer && matches($0) }
    }
}

// Use elapsed time even when the app is backgrounded. Real answer text
// extends the idle deadline, but a stream cannot occupy the composer forever.
private struct AlphaReplyDeadline {
    private let limit: TimeInterval
    private(set) var expires: TimeInterval
    init(start: TimeInterval) {
        limit = start + 180
        expires = start + 75
    }
    mutating func progress(at now: TimeInterval) {
        expires = min(limit, now + 75)
    }
}

private struct AlphaRetryStore {
    let user: String
    let session: String

    private func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func folder() throws -> URL {
        guard !user.isEmpty, UUID(uuidString: session) != nil else { throw AlphaChatFailure.outboxUnavailable }
        let root = try AlphaChatOutbox.protectedFile(sessionID: session).deletingLastPathComponent()
        let directory = root.appendingPathComponent(key(user + "/" + session.lowercased()), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.complete])
        return directory
    }

    func save(_ turn: AlphaRetryTurn) throws {
        let url = try folder().appendingPathComponent(key(turn.id) + ".json")
        try JSONEncoder().encode(turn).write(to: url, options: [.atomic, .completeFileProtection])
    }

    func remove(_ turn: AlphaRetryTurn) throws {
        let url = try folder().appendingPathComponent(key(turn.id) + ".json")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func restore() async -> [AlphaRetryTurn] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(), includingPropertiesForKeys: nil)) ?? []
        var turns = files.compactMap { url -> AlphaRetryTurn? in
            guard url.pathExtension == "json",
                  let turn = try? JSONDecoder().decode(AlphaRetryTurn.self, from: Data(contentsOf: url)),
                  key(turn.id) + ".json" == url.lastPathComponent else { return nil }
            return turn
        }
        // Migrate the single-slot outbox only for an authenticated main
        // session. Never delete its only copy if protected storage is locked.
        if !Task.isCancelled, let old = try? AlphaChatOutbox.read(sessionID: session) {
            var turn = AlphaRetryTurn(old, session: session, afterID: nil)
            turn.legacy = true
            if !turns.contains(where: { $0.id == turn.id }) { turns.append(turn) }
            if (try? save(turn)) != nil { try? AlphaChatOutbox.remove(sessionID: session) }
        }
        return turns.sorted { $0.created < $1.created }
    }
}

private enum AlphaChatFailure: Error {
    case malformedResponse, outboxUnavailable
    case server(String)
}

private enum AlphaChatSSE {
    struct Result: Decodable {
        let userMessage: AlphaChatMessage
        let aiMessages: [AlphaChatMessage]

        enum CodingKeys: String, CodingKey {
            case userMessage = "user_message"
            case aiMessages = "ai_messages"
        }
    }

    static func json(_ bytes: URLSession.AsyncBytes) async throws -> Result {
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8 * 1024 * 1024 else { throw AlphaChatFailure.malformedResponse }
            data.append(byte)
        }
        return try JSONDecoder().decode(Result.self, from: data)
    }

    private struct Event: Decodable {
        let type: String
        let text: String?
        let message: String?
        let userMessage: AlphaChatMessage?
        let aiMessages: [AlphaChatMessage]?

        enum CodingKeys: String, CodingKey {
            case type, text, message
            case userMessage = "user_message"
            case aiMessages = "ai_messages"
        }
    }

    static func read(_ bytes: URLSession.AsyncBytes, finishOnDone: Bool, onDelta: @escaping @MainActor (String) -> Void) async throws -> Result {
        var line = Data()
        var fields: [String] = []
        var result: Result?
        for try await byte in bytes {
            if byte != 10 {
                line.append(byte)
                continue
            }
            if line.last == 13 { line.removeLast() }
            if line.isEmpty {
                // The main endpoint persists the answer before done. A slow
                // or broken transport teardown cannot undo its receipt.
                if let completed = try await read(fields, onDelta: onDelta) {
                    if finishOnDone { return completed }
                    result = completed
                }
                fields.removeAll(keepingCapacity: true)
            } else {
                append(line, to: &fields)
            }
            line.removeAll(keepingCapacity: true)
        }
        if !line.isEmpty { append(line, to: &fields) }
        if let completed = try await read(fields, onDelta: onDelta) { result = completed }
        if let result { return result }
        throw AlphaChatFailure.malformedResponse
    }

    private static func append(_ line: Data, to fields: inout [String]) {
        let field = String(decoding: line, as: UTF8.self)
        guard field.hasPrefix("data:") else { return }
        let payload = field.dropFirst(5)
        fields.append(String(payload.first == " " ? payload.dropFirst() : payload))
    }

    private static func read(_ fields: [String], onDelta: @escaping @MainActor (String) -> Void) async throws -> Result? {
        guard !fields.isEmpty else { return nil }
        let event = try JSONDecoder().decode(Event.self, from: Data(fields.joined(separator: "\n").utf8))
        switch event.type {
        case "delta":
            if let text = event.text { await onDelta(text) }
        case "error":
            throw AlphaChatFailure.server(event.message ?? "Could not complete the reply. Please retry.")
        case "done":
            guard let user = event.userMessage, let replies = event.aiMessages else { throw AlphaChatFailure.malformedResponse }
            return Result(userMessage: user, aiMessages: replies)
        default:
            break
        }
        return nil
    }
}

@MainActor
private struct AlphaChatPhotos: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let message: AlphaChatMessage
    let model: AlphaChatModel
    @State private var thumbnails: [String?] = []
    @State private var imageError = false
    @State private var loading = true
    @State private var selected: Int?
    @State private var original: UIImage?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    if loading { ProgressView() }
                    if imageError {
                        Button(t("Retry", "重试")) {
                            Task {
                                if let selected { await loadOriginal(selected) }
                                else { await loadThumbnails() }
                            }
                        }
                    }
                    if let original {
                        Image(uiImage: original).resizable().scaledToFit()
                            .accessibilityLabel(t("Original photo", "原始照片"))
                    } else {
                        ForEach(Array(thumbnails.enumerated()), id: \.offset) { index, thumbnail in
                            Button { Task { await loadOriginal(index) } } label: {
                                if let thumbnail, let image = decode(thumbnail) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                } else {
                                    Label(t("Open photo", "打开照片"), systemImage: "photo")
                                }
                            }
                            .disabled(loading)
                            .accessibilityLabel(t("Open photo \(index + 1)", "打开第 \(index + 1) 张照片"))
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle(t("Photos", "照片"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if original != nil {
                        Button(t("All photos", "全部照片")) {
                            original = nil
                            selected = nil
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("Done", "完成")) { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task { await loadThumbnails() }
    }

    private func loadThumbnails() async {
        loading = true
        imageError = false
        defer { loading = false }
        do {
            thumbnails = try await model.photoThumbnails(message)
            imageError = thumbnails.isEmpty
        } catch {
            model.recoverIfUnauthorized(error)
            imageError = true
        }
    }

    private func loadOriginal(_ index: Int) async {
        loading = true
        imageError = false
        selected = index
        defer { loading = false }
        do {
            original = decode(try await model.photo(message, index: index))
            imageError = original == nil
        } catch {
            model.recoverIfUnauthorized(error)
            imageError = true
        }
    }

    private func decode(_ dataURI: String) -> UIImage? {
        guard let comma = dataURI.firstIndex(of: ","),
              let bytes = Data(base64Encoded: String(dataURI[dataURI.index(after: comma)...])) else { return nil }
        return UIImage(data: bytes)
    }

    private func t(_ english: String, _ chinese: String) -> String {
        locale.languageCode == "zh" ? chinese : english
    }
}
