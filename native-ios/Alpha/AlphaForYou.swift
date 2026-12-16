import AVFoundation
import CoreText
#if !NURI_PUBLIC
import CryptoKit
#endif
import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import PhotosUI
import ImageIO

struct AlphaForYou: View {
    let userID: String
    let token: String
    let localeCode: String
    let aiAllowed: Bool
    let onUnauthorized: () -> Void

    var body: some View {
        ForYouPage(
            userID: userID,
            service: ForYouService(token: token, language: ForYouLanguage(localeCode), aiAllowed: aiAllowed),
            onUnauthorized: onUnauthorized
        )
        .id(userID + ":" + localeCode + ":" + String(aiAllowed))
    }
}

struct AlphaForYouDailyArticle: View {
    let userID: String
    let token: String
    let localeCode: String
    let aiAllowed: Bool
    let itemID: String
    let title: String
    let isVideo: Bool
    let onExit: () -> Void
    let onUnauthorized: () -> Void

    var body: some View {
        let reference = ForYouReference(kind: isVideo ? .dailyVideo : .dailyPost, itemID: itemID)
        let item = ForYouItem(reference: reference, title: title)
        return ForYouDetail(
            userID: userID,
            item: item,
            service: ForYouService(token: token, language: ForYouLanguage(localeCode), aiAllowed: aiAllowed),
            onExit: onExit, onUnauthorized: onUnauthorized
        )
        .task(id: item.id) {
            guard !Task.isCancelled, ForYouReference.validID(itemID) else { return }
            var history = ForYouHistory.read(userID: userID)
            history.remember([item])
            history.persist(userID: userID)
        }
    }
}

struct PushOriginArticle: View {
    let link: PushContentLink
    let userID: String
    let token: String
    let aiAllowed: Bool
    let locale: String
    let onExit: () -> Void
    let onUnauthorized: () -> Void
    var body: some View {
        if let ref = link.reference {
            ForYouDetail(userID: userID, item: ForYouItem(reference: ref, title: ""),
                         service: ForYouService(token: token, language: ForYouLanguage(locale), aiAllowed: aiAllowed),
                         readOnly: true, onExit: onExit, onUnauthorized: onUnauthorized)
        } else {
            Button(ForYouLanguage(locale).copy("Unavailable · Close", "内容不可用 · 关闭", "內容不可用 · 關閉")) { onExit() }
        }
    }
}

#if !NURI_PUBLIC
// Only IDs and the reader's selected language cross the wire. Source revisions
// prevent an edited event from inheriting an earlier translation in this view.
struct AlphaEventTranslations {
    struct Source: Hashable, Codable, Sendable {
        let id: String
        private let revision: Data

        init(id: String, description: String, notes: String?) {
            self.id = id
            revision = Data(SHA256.hash(data: Data((description + "\0" + (notes ?? "")).utf8)))
        }
    }

    struct Request: Equatable, Sendable {
        let token: String
        let locale: String
        let sources: [Source]

        init?(token: String, language: String, allowed: Bool, sources: [Source]) {
            guard allowed, !token.isEmpty else { return nil }
            var seen = Set<String>()
            let unique = sources.filter {
                $0.id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil && seen.insert($0.id).inserted
            }
            guard !unique.isEmpty else { return nil }
            self.token = token
            self.locale = ForYouLanguage(language).code
            self.sources = Array(unique.prefix(8))
        }
    }

    // No title, venue, price, date, URL or location field can be replaced.
    struct Copy: Decodable {
        let id: String
        let description: String
        let summary: String
        let registration_notes: String?
    }
    private struct Response: Decodable {
        let locale: String
        let items: [Copy]
    }
    private struct Body: Encodable {
        let item_ids: [String]
        let locale: String
        let ai_consent_version = AlphaAPI.aiConsentVersion
    }

    private var owner: String?
    private var language: String?
    private var values: [Source: Copy] = [:]

    func text(_ source: Source?, for request: Request?) -> Copy? {
        guard let source, let request, request.token == owner, request.locale == language,
              request.sources.contains(source) else { return nil }
        return values[source]
    }

    // Render originals immediately. Keep successes from a partial batch while
    // retrying just the missing IDs once. Never mutate the stored event/history.
    @MainActor func load(_ request: Request?, update: (Self) -> Void) async {
        guard !Task.isCancelled else { return }
        guard let request else { update(Self()); return }
        var result = Self()
        result.owner = request.token
        result.language = request.locale
        for source in request.sources { result.values[source] = text(source, for: request) }
        update(result)
        for attempt in 0...1 {
            let pending = request.sources.filter { result.values[$0] == nil }
            guard !pending.isEmpty, !Task.isCancelled else { return }
            do {
                if attempt > 0 { try await Task.sleep(nanoseconds: 800_000_000) }
                try Task.checkCancellation()
                let reply: Response = try await AlphaAPI().send(
                    "/feed/local-activities/translations", token: request.token, timeout: 22,
                    body: Body(item_ids: pending.map(\.id), locale: request.locale)
                )
                guard !Task.isCancelled, reply.locale == request.locale else { return }
                let grouped = Dictionary(grouping: reply.items, by: \.id)
                for source in pending {
                    guard let matches = grouped[source.id], matches.count == 1, let copy = matches.first,
                          !copy.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !copy.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    result.values[source] = copy
                }
                update(result)
            } catch let error as AlphaAPIError where error.isTransient {
                continue
            } catch { return }
        }
    }
}
#endif

private struct ForYouPage: View {
    let userID: String
    let service: ForYouService
    let onUnauthorized: () -> Void

    @State private var today: [ForYouItem] = []
    @State private var history = ForYouHistory()
    @State private var showingSaved = false
    @State private var loading = true
    @State private var pending = false
    @State private var failed = false
    private struct ReaderRoute: Identifiable {
        let item: ForYouItem
        let listen: Bool
        var id: String { item.id }
    }
    @State private var selected: ReaderRoute?
    @State private var loadID: UUID?
    @State private var activityClock = Date.now
#if !NURI_PUBLIC
    @State private var eventText = AlphaEventTranslations()
    private var eventRequest: AlphaEventTranslations.Request? {
        .init(token: service.token, language: language.code, allowed: service.aiAllowed,
              sources: visibleToday.compactMap(\.eventSource))
    }
#endif

    private var language: ForYouLanguage { service.language }
    private var dateLabel: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.code == "en" ? "en-US" : language.code)
        formatter.dateFormat = language.code == "en" ? "EEEE, MMMM d" : "M月d日 EEEE"
        return formatter.string(from: .now)
    }
    private var visibleToday: [ForYouItem] {
        today.filter { !history.isHidden($0.id) && !$0.hasEnded(at: activityClock) }
    }

    private var nextActivityEnd: Date? {
        (today + history.recent + history.saved).compactMap(\.activityEnd).filter { $0 > activityClock }.min()
    }

    private var collection: [ForYouItem] {
        guard !showingSaved else { return history.saved }
        let visible = Set(visibleToday.map(\.id))
        return history.recent.filter { !visible.contains($0.id) && !history.isHidden($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ForYouNavigation(title: language.pageTitle, language: language)
            ScrollView(showsIndicators: false) {
                content
            }
            .refreshable { await refresh() }
        }
        .background { ForYouBackdrop() }
        .navigationBarHidden(true)
        .accessibilityIdentifier("alpha-push-hub")
        .fullScreenCover(item: $selected) { route in
            detail(route.item, listen: route.listen)
        }
        .task(id: service.token) { await refresh() }
#if !NURI_PUBLIC
        .task(id: eventRequest) { [request = eventRequest] in
            await eventText.load(request) { eventText = $0 }
        }
#endif
        .onAppear { history = ForYouHistory.read(userID: userID); activityClock = .now }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            activityClock = .now
        }
        .task(id: nextActivityEnd) {
            guard let end = nextActivityEnd else { return }
            await waitForActivityEnd(end)
            if !Task.isCancelled { activityClock = .now }
        }
    }

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(dateLabel)
                    .font(.system(size: 12))
                    .frame(minHeight: 24, alignment: .leading)
                Text(language.copy("Today’s picks", "今日推荐", "今日推薦"))
                    .font(ForYouFont.serif(32))
                    .frame(height: 42, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
            .foregroundStyle(ForYouColor.plum)
            .padding(.leading, 20)
            .padding(.top, 14)
            .padding(.bottom, 18)

            if visibleToday.isEmpty {
                emptyToday
            } else {
                ForEach(Array(visibleToday.enumerated()), id: \.element.id) { index, item in
                    todayCard(item, index: index)
                        .padding(.bottom, 10)
                }
            }

            HStack {
                Text(showingSaved ? language.saved : language.recent)
                    .font(.system(size: 20, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(showingSaved ? language.copy("Recent", "最近推荐", "最近推薦") : language.saved) {
                    showingSaved.toggle()
                }
                .font(.system(size: 14))
                .foregroundStyle(ForYouColor.accent)
                .frame(width: 88, alignment: .trailing)
                .frame(minHeight: 44)
                .accessibilityLabel(showingSaved ? language.recent : language.saved)
                .accessibilityIdentifier("push-saved-toggle")
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)

            if collection.isEmpty {
                ForYouFont.text(showingSaved
                    ? language.copy("No saved articles yet.", "还没有收藏的内容。", "還沒有收藏的內容。")
                    : language.copy("Earlier recommendations will appear here.", "之前推送给你的内容会在这里显示。", "之前推薦給你的內容會在這裡顯示。"),
                    size: 14, lineHeight: 22)
                    .foregroundStyle(ForYouColor.quiet)
                    .padding(.leading, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(collection) { item in
                        Button { selected = ReaderRoute(item: item, listen: false) } label: {
                            historyRow(item)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("push-history-item")
                    }
                }
                .padding(12)
                .background { ForYouSurface(radius: 24) }
            }
        }
        .foregroundStyle(ForYouColor.ink)
        .padding(.horizontal, 12)
        .padding(.bottom, 16)
    }

    private var emptyToday: some View {
        VStack(spacing: 8) {
            if loading {
                ProgressView().tint(ForYouColor.accent)
            } else {
                Text(emptyMessage)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                Button(language.copy("Refresh", "刷新", "重新整理")) { Task { await refresh() } }
                    .font(.subheadline)
                    .foregroundColor(ForYouColor.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(25)
        .background { ForYouSurface(radius: 24) }
    }

    private var emptyMessage: String {
        if !service.aiAllowed {
            return language.copy("Enable AI recommendations in Settings to see your picks.", "在设置中允许 AI 推荐，即可查看今日推荐。", "在設定中允許 AI 推薦，即可查看今日推薦。")
        }
        if pending {
            return language.copy("Nuri is preparing your recommendations.", "Nuri 正在整理推荐。", "Nuri 正在整理推薦。")
        }
        if failed {
            return language.copy("Recommendations couldn’t load. Try again.", "暂时无法加载推荐，请重试。", "暫時無法載入推薦，請重試。")
        }
        return language.copy("No new recommendations yet.", "暂时没有新的推荐。", "暫時沒有新的推薦。")
    }

    private func todayCard(_ item: ForYouItem, index: Int) -> some View {
        let isFirst = index == 0
#if NURI_PUBLIC
        let summary = item.summary
#else
        let summary = eventText.text(item.eventSource, for: eventRequest)?.summary ?? item.summary
#endif
        return VStack(alignment: .leading, spacing: 0) {
            Button { selected = ReaderRoute(item: item, listen: false) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    if item.image != nil || item.previewPage != nil || isFirst {
                        ForYouCover(item: item)
                            .frame(height: isFirst ? 184 : 122)
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .padding(.bottom, 12)
                    }
                    ForYouFont.text(item.reference.label(language), size: 12, lineHeight: 20)
                        .foregroundStyle(ForYouColor.quiet)
                    ForYouFont.text(item.title, size: 24, lineHeight: 32, weight: .bold, serif: isFirst)
                        .padding(.bottom, 3)
                    if let summary {
                        ForYouFont.text(summary, size: 14, lineHeight: 22, limit: 2)
                            .foregroundStyle(ForYouColor.quiet)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.title)
#if !NURI_PUBLIC
            .accessibilityValue(item.eventSource != nil ? (summary ?? "") : "")
#endif
            .accessibilityIdentifier("push-today-item-\(index)")
            if item.canListen {
                Button { selected = ReaderRoute(item: item, listen: true) } label: {
                    ForYouListenLabel(language: language)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 8)
                .accessibilityIdentifier("push-today-listen-\(index)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background { ForYouSurface(radius: 28, whiteOpacity: 186 / 255) }
    }

    private func historyRow(_ item: ForYouItem) -> some View {
        HStack(spacing: 12) {
            ForYouCover(item: item)
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Text(item.hasEnded(at: activityClock) ? language.activityEnded : item.reference.label(language))
                    .font(.system(size: 12)).foregroundColor(ForYouColor.quiet)
            }
            Spacer()
            ForYouIcon(name: "AlphaPushRight")
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 6)
        .frame(minHeight: 76)
        .contentShape(Rectangle())
    }

    private func detail(_ item: ForYouItem, listen: Bool = false) -> some View {
        var page = ForYouDetail(
            userID: userID,
            item: item,
            service: service,
            openListening: listen,
            today: visibleToday,
            onHistoryChanged: { history = ForYouHistory.read(userID: userID) },
            onExit: { selected = nil },
            onUnauthorized: onUnauthorized
        )
#if !NURI_PUBLIC
        page.listTranslations = eventText
#endif
        return page
    }

    @MainActor private func refresh() async {
        let generation = UUID()
        loadID = generation
        loading = true
        failed = false
        pending = false
        history = ForYouHistory.read(userID: userID)
#if NURI_PUBLIC
        let kinds: [ForYouKind] = service.aiAllowed ? [.dailyPost, .personalized, .dailyVideo] : []
#else
        let kinds: [ForYouKind] = service.aiAllowed ? ForYouKind.allCases : [.localActivity]
#endif
        await withTaskGroup(of: ForYouRefresh.self) { group in
            for kind in kinds {
                group.addTask { await service.fetch(kind) }
            }
            group.addTask { await service.delivered() }
#if !NURI_PUBLIC
            group.addTask {
                do { return .feedback(try await PushFeedbackClient(token: service.token).all()) }
                catch AlphaAPIError.unauthorized { return .unauthorized }
                catch { return .feedback([]) } // Keep the user cache offline or against a legacy API.
            }
#endif
            var groups: [ForYouKind: [ForYouItem]] = [:]
            for await result in group {
                guard loadID == generation, !Task.isCancelled else { return }
                switch result {
                case .cards(let kind, let items, let preparing):
                    var seen = Set<String>()
                    groups[kind] = items.filter { seen.insert($0.id).inserted }
                    pending = pending || preparing
                    today = kinds.flatMap { groups[$0] ?? [] }
                    remember(items)
                case .feedback(let records):
                    history = ForYouHistory.read(userID: userID)
                    for record in records.reversed() { history.apply(record) }
                    history.persist(userID: userID)
                case .history(let items):
                    remember(items)
                case .failed:
                    failed = true
                case .unauthorized:
                    group.cancelAll()
                    onUnauthorized()
                    return
                }
            }
        }
        guard loadID == generation, !Task.isCancelled else { return }
        loading = false
    }

    @MainActor private func remember(_ items: [ForYouItem]) {
        guard !items.isEmpty else { return }
        history = ForYouHistory.read(userID: userID)
        history.remember(items)
        history.persist(userID: userID)
    }

}

private struct ForYouDetail: View {
    let userID: String
    let item: ForYouItem
    let service: ForYouService
    var readOnly = false
    var openListening = false
    var today: [ForYouItem] = []
    var onHistoryChanged: () -> Void = {}
    var onExit: (() -> Void)? = nil
    let onUnauthorized: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var article: ForYouArticle?
    @State private var error: String?
    @State private var loading = true
    @State private var saved = false
    @State private var hidden = false
    @State private var collapsed = Set<Int>()
    private struct SourceSelection: Identifiable {
        let id = UUID()
        let links: [ForYouArticle.Source]
    }
    @State private var activeSources: SourceSelection?
    @State private var reasons = Set<String>()
    @State private var syncing = false
    @State private var retryRequest: PushFeedbackRequest?
    @State private var syncError = false
    @State private var feedbackNotice: String?
    @State private var atEnd = false
    @StateObject private var readingMemory = ScrollMemory()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var touching = false
    @State private var dockHeight: CGFloat = 64
    @State private var branchActive = false
    @State private var hasBranch = false
    @State private var resumeRequest = 0
    @State private var copyToken: UUID?
    @State private var showingOriginal = false
    @State private var captions: [String] = []
    private final class MotionClock { var deadline: TimeInterval = 0 }
    @State private var motion = MotionClock()
    @State private var jumpVisible = false
    @State private var editorFocused = false
    @State private var galleryIndex = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showGallery = false
    @State private var gallery: [URL] = []
    @State private var showingFeedback = false
    @State private var showingPlayer = false
    @State private var recordedOpen = false
    @State private var attempt = 0
    @State private var activityUnavailable = false
#if !NURI_PUBLIC
    var listTranslations = AlphaEventTranslations()
    @State private var detailTranslations = AlphaEventTranslations()
    private var eventRequest: AlphaEventTranslations.Request? {
        guard let source = article?.item.eventSource else { return nil }
        return .init(token: service.token, language: language.code, allowed: service.aiAllowed, sources: [source])
    }
#endif

    private var displayedArticle: ForYouArticle? {
#if !NURI_PUBLIC
        guard var value = article, var event = value.eventInfo, let source = value.item.eventSource,
              let text = detailTranslations.text(source, for: eventRequest) ?? listTranslations.text(source, for: eventRequest)
        else { return article }
        event.details = text.description
        if event.attendance != nil, let notes = text.registration_notes, !notes.isEmpty { event.attendance = notes }
        value.eventInfo = event
        value.item.summary = text.summary
        value.sections = Array(value.sections.prefix(1)) + [.init(title: nil, body: text.description)]
        return value
#else
        return article
#endif
    }

    private var language: ForYouLanguage { service.language }


    var body: some View {
        VStack(spacing: 0) {
            if let article = displayedArticle {
                if canDiscuss {
                    AlphaChat(userID: userID, token: service.token,
                              push: PushChatEntry(id: item.id, content: article.item.reference.link(language.code),
                                                  reader: AnyView(reader(article)), onEditorFocus: { focused in
                                                    editorFocused = focused
                                                    if !focused { markScrollActivity() }
                                                  }, controlsVisible: jumpVisible || voiceOver,
                                                  onComposerHeight: { if dockHeight != $0 { dockHeight = $0 } },
                                                  onBranchChange: { branchActive = $0 },
                                                  onContinueAvailable: { hasBranch = $0 },
                                                  resumeRequest: resumeRequest,
                                                  onShowSources: { presentSources(article.links) },
                                                  sourceCount: article.links.count, sourceURL: article.links.first?.url,
                                                  sourceThumbnail: article.links.first?.thumbnail),
                              onUnauthorized: onUnauthorized, aiAllowed: service.aiAllowed)
                        .environment(\.locale, Locale(identifier: language.code))
                } else { reader(article) }
            } else if loading {
                readerBack
                ProgressView().tint(ForYouColor.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                readerBack
                VStack(spacing: 12) {
                    Text(activityUnavailable
                         ? language.copy("This event is no longer available.", "这场活动的详情已不可用。", "這場活動的詳情已無法查看。")
                         : error ?? language.copy("This recommendation is unavailable.", "这条推荐暂时不可用。", "這則推薦暫時無法使用。"))
                        .multilineTextAlignment(.center)
                    // A withdrawn source must not strand a saved item or a dislike.
                    if saved {
                        Button(language.copy("Remove from Saved", "取消收藏", "取消收藏")) { update("unsave") }
                            .frame(minHeight: 44).disabled(syncing || retryRequest != nil)
                    }
                    if hidden {
                        Button(language.copy("Undo dislike", "撤销不喜欢", "撤銷不喜歡")) { update("undo_dislike") }
                            .frame(minHeight: 44).disabled(syncing || retryRequest != nil)
                    }
                    if syncing { ProgressView() }
                    feedbackStatus
                    if activityUnavailable {
                        Button(language.copy("Go back", "返回上一页", "返回上一頁")) { exitReader() }
                            .foregroundStyle(ForYouColor.accent)
                    } else {
                        Button(language.copy("Try again", "重试", "重試")) { attempt += 1 }
                            .foregroundStyle(ForYouColor.accent)
                            .disabled(syncing)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(ForYouColor.ink)
        .background { ForYouBackdrop() }
        .navigationBarHidden(true)
        .accessibilityIdentifier("alpha-push-reader")
        .task(id: attempt) {
            // Full-screen covers can re-trigger appearance. Keep the original
            // reader and scroll anchor intact when dismissing a photo or audio.
            guard article == nil else { return }
            await load()
        }
#if !NURI_PUBLIC
        .task(id: eventRequest) { [request = eventRequest] in
            guard let request else { return }
            let cached = detailTranslations.text(request.sources.first, for: request) == nil ? listTranslations : detailTranslations
            await cached.load(request) { detailTranslations = $0 }
        }
#endif
        .task(id: article?.item.activityEnd) {
            guard let end = article?.item.activityEnd, article?.item.endedByServer != true else { return }
            await waitForActivityEnd(end)
            if !Task.isCancelled { article?.item.endedByServer = true }
        }
        .sheet(item: $activeSources) { selection in
            sourceSheet(selection.links)
                .accessibilityAction(.escape) { activeSources = nil }
                .modifier(PushSheetSize(height: 399))
        }
        .sheet(isPresented: $showingFeedback) {
            reasonSheet.modifier(PushSheetSize(height: 148, expandsToMedium: true))
        }
        .fullScreenCover(isPresented: $showGallery) { galleryScreen }
        .sheet(isPresented: $showingOriginal) { if let article { originalSheet(article) } }
        .fullScreenCover(isPresented: $showingPlayer) {
            if let article, article.item.canListen {
                ForYouNarrationPlayer(initial: article, today: today, userID: userID, service: service) {
                    showingPlayer = false
                }
            }
        }
    }

    private func exitReader() {
        if let onExit { onExit() } else { dismiss() }
    }

    private var readerBack: some View {
        let ref = article?.item.reference ?? item.reference
        let title = ref.template == "U7" ? language.copy("Safety alert", "安全提醒", "安全提醒")
            : ref.kind == .localActivity ? language.copy("Activities", "活动", "活動")
            : language.copy("Push", "推送", "推送")
        return PushNavigationRow(title: title, label: language.copy("Back", "返回", "返回"),
                                 identifier: "push-reader-back", action: exitReader)
    }

    private var covered: Bool {
        branchActive || activeSources != nil || showGallery || showingPlayer || showingFeedback || showingOriginal
    }

    private var canDiscuss: Bool {
        service.aiAllowed && !readOnly && article?.allowsNewActions == true
    }

    private func reader(_ article: ForYouArticle) -> some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                readerBack
                    .padding(.top, -min(11, max(0, viewport.safeAreaInsets.top - 48)))
                    .padding(.bottom, article.isReading ? 0 : 8)
                    .zIndex(1)
                ScrollView {
                    VStack(spacing: 16) {
                        if article.isReading {
                            readerHeading(article)
                        }
                        if !article.sourceAvailable {
                            Text(language.copy("Source unavailable. New feedback and questions are paused.",
                                               "来源暂不可用，暂时无法新增反馈或提问。",
                                               "來源暫時無法使用，暫時無法新增回饋或提問。"))
                                .font(NuriTheme.font(14)).modifier(CardSurface())
                        }
                        story(article)
                        feedbackActions(article)
                        if hasBranch && canDiscuss {
                            Button { resumeRequest += 1 } label: {
                                HStack {
                                    Text(language.copy("Continue chatting with Nuri", "继续与 Nuri 聊聊", "繼續與 Nuri 聊聊"))
                                    Spacer()
                                    NuriIcon(name: "chevron.right", size: 20)
                                }.font(NuriTheme.font()).lineSpacing(5).modifier(CardSurface())
                            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("continuePushBranch")
                        }
                        Color.clear.frame(height: max(100, dockHeight + 12))
                    }
                    .frame(width: max(0, viewport.size.width - NuriMetrics.pageInset * 2))
                    .padding(.horizontal, NuriMetrics.pageInset)
                    .background(ScrollActivityProbe(memory: readingMemory) { event in
                        guard !covered else { return }
                        if atEnd != event.atEnd { atEnd = event.atEnd }
                        if event.scrolling { markScrollActivity(touching: event.touching) }
                    })
                }
                .accessibilityIdentifier("articleScroll")
                .modifier(InteractivePushKeyboard())
                .simultaneousGesture(TapGesture().onEnded { markScrollActivity() })
                .overlay(alignment: .bottomTrailing) { jumpControl }
                .overlay(alignment: .bottom) {
                    if let copyToken {
                        CopyNotice(label: language.copy("Copied", "已复制", "已複製"))
                            .padding(.bottom, max(120, dockHeight + 12))
                            .task(id: copyToken) {
                                try? await Task.sleep(nanoseconds: 1_400_000_000)
                                if !Task.isCancelled && self.copyToken == copyToken { self.copyToken = nil }
                            }
                    }
                }
            }
            .foregroundColor(NuriTheme.ink).tint(NuriTheme.accent)
            .background { NuriBackground() }
            .accessibilityAction(.escape) { exitReader() }
            .onAppear { readingMemory.setSuspended(covered); if !covered { readingMemory.restore() } }
            .onChange(of: covered) { obscured in readingMemory.setSuspended(obscured) }
            .onChange(of: editorFocused) { if !$0 && !covered { readingMemory.restore() } }
            .onDisappear { readingMemory.setSuspended(true); touching = false }
            .task(id: jumpVisible) {
                guard jumpVisible else { return }
                while !Task.isCancelled {
                    let remaining = motion.deadline - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0, !touching {
                        jumpVisible = false
                        return
                    }
                    do { try await Task.sleep(nanoseconds: UInt64(max(0.15, remaining) * 1_000_000_000)) }
                    catch { return }
                }
            }
        }
    }

    @ViewBuilder private var jumpControl: some View {
        if (jumpVisible || voiceOver) && !editorFocused {
            Button {
                markScrollActivity()
                readingMemory.jump(toEnd: !atEnd, animated: !reduceMotion)
            } label: {
                NuriIcon(name: "arrow.down", size: 20)
                    .rotationEffect(.degrees(atEnd ? 180 : 0))
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: atEnd)
                    .frame(width: 32, height: 32).background(GlassLens())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(StableButtonStyle()).accessibilityIdentifier("jumpArticle")
            .accessibilityLabel(atEnd ? language.copy("Back to top", "回到文章顶部", "回到文章頂部")
                                      : language.copy("Jump to end", "滑到文章底部", "滑到文章底部"))
            .padding(.trailing, 24).padding(.bottom, canDiscuss ? dockHeight + 4 : 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func markScrollActivity(touching: Bool = false) {
        if self.touching != touching { self.touching = touching }
        motion.deadline = ProcessInfo.processInfo.systemUptime + 2
        if !jumpVisible { jumpVisible = true }
    }

    private func readerDate(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: language.code)
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = language.copy("MMM d, yyyy · HH:mm", "yyyy年M月d日 · HH:mm", "yyyy年M月d日 · HH:mm")
        return format.string(from: date)
    }

    private func readingLabel(_ article: ForYouArticle) -> String {
        let label: String
        if article.item.reference.kind == .dailyPost {
            label = language.copy("Quick read", "短读", "短讀")
        } else if article.item.reference.kind == .dailyVideo || article.item.reference.template == "U3" {
            label = language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀")
        } else {
            label = language.copy("In depth", "长文阅读", "長文閱讀")
        }
        let minutes = article.readingMinutes ?? max(1, Int(ceil(Double(article.bodyText.count) / (language.code == "en" ? 1050 : 350))))
        return label + language.copy(" · About \(minutes) min", " · 约 \(minutes) 分钟", " · 約 \(minutes) 分鐘")
    }

    private func readerHeading(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if article.item.published != nil || article.item.canListen {
                // Reserve the control's measured height without moving its original upper-right anchor.
                HStack(alignment: .top, spacing: 8) {
                    if let date = article.item.published {
                        Text(readerDate(date)).font(NuriTheme.font(12))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 21)
                    }
                    Spacer(minLength: 0)
                    if article.item.canListen {
                        Button { showingPlayer = true } label: {
                            HStack(spacing: 4) {
                                NuriIcon(name: "headphones", size: 16, tint: NuriTheme.ink)
                                Text(language.copy("Listen", "听全文", "聽全文")).lineLimit(1)
                            }.font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                                .padding(.horizontal, 7).frame(minWidth: 70, minHeight: 32)
                                .background { Capsule().fill(.white.opacity(0.55))
                                    .shadow(color: NuriTheme.ink.opacity(0.14), radius: 9, y: 2) }
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("push-article-listen")
                            .fixedSize()
                    }
                }
                .padding(.leading, NuriMetrics.cardInset)
            }
            Text(article.item.title).font(NuriTheme.font(32, bold: true, serif: true))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 84, alignment: .bottomLeading)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, NuriMetrics.cardInset)
            Text(readingLabel(article))
                .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 22)
                .padding(.horizontal, NuriMetrics.cardInset)
        }
        .foregroundColor(NuriTheme.title)
        .padding(.bottom, 7)
    }

    @ViewBuilder private func story(_ article: ForYouArticle) -> some View {
        if !article.isReading {
            LabResourceContent(article: article, language: language, showSources: presentSources,
                               openSource: openArticleLink, showGallery: openGallery)
        } else if article.item.reference.kind == .dailyVideo || article.item.reference.template == "U3" {
            mediaGuide(article)
        } else if article.item.reference.kind == .dailyPost {
            tips(article)
        } else {
            longArticle(article)
        }
    }

    private func presentSources(_ links: [ForYouArticle.Source]) {
        if !links.isEmpty { activeSources = SourceSelection(links: links) }
    }

    private func openArticleLink(_ url: URL) {
        openURL(url)
        Task { await service.record(item.reference, event: "external_resource_click") }
    }

    @ViewBuilder private func sourceIntro(_ article: ForYouArticle) -> some View {
        let count = article.links.count
        if count > 0 {
            Button { presentSources(article.links) } label: {
                HStack(spacing: 8) {
                    Text(language.copy("Compiled by Nuri · \(count) sources", "Nuri整理 · 参考 \(count) 篇内容", "Nuri整理 · 參考 \(count) 篇內容"))
                    NuriIcon(name: "chevron.right", size: 20)
                }.font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 32)
            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("openSources")
        } else {
            guideLabel
        }
    }

    private var guideLabel: some View {
        Text(language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀"))
            .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 32)
    }

    @ViewBuilder private func citation(_ links: [ForYouArticle.Source]) -> some View {
        if let first = links.first {
            Button { presentSources(links) } label: {
                HStack(spacing: 6) {
                    readerSourceThumbnail(first, side: 26)
                    if links.count > 1 { Text("+\(links.count - 1)").font(NuriTheme.font(12)) }
                }.padding(.horizontal, 8).padding(.vertical, 6).background(ForYouColor.sourcePaper, in: Capsule())
            }.buttonStyle(StableButtonStyle()).frame(minHeight: 44)
                .accessibilityLabel(language.copy("View \(links.count) sources", "查看 \(links.count) 篇参考来源", "查看 \(links.count) 篇參考來源"))
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).font(NuriTheme.font()).lineSpacing(NuriMetrics.bodyLineSpacing).fixedSize(horizontal: false, vertical: true)
    }

    private func tips(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sourceIntro(article)
            if article.sections.isEmpty, let summary = article.item.summary {
                paragraph(summary)
            }
            if article.sections.isEmpty, let cover = article.item.image { images([cover], caption: article.item.title, stack: true) }
            VStack(spacing: 0) {
                ForEach(Array(article.sections.enumerated()), id: \.offset) { index, point in
                    HStack(alignment: .top, spacing: 12) {
                        Text(String(format: "%02d", index + 1)).font(NuriTheme.font(12, bold: true))
                            .frame(width: 28, height: 28)
                            .background(NuriTheme.accent.opacity(0.2), in: Circle())
                        VStack(alignment: .leading, spacing: 8) {
                            if let title = point.title {
                                Text(title).font(NuriTheme.font(20, bold: true)).fixedSize(horizontal: false, vertical: true)
                            }
                            paragraph(point.body)
                            citation(point.links)
                            let pictures = index == 0 && point.images.isEmpty ? article.item.image.map { [$0] } ?? [] : point.images
                            if !pictures.isEmpty { images(pictures, caption: point.title ?? article.item.title, stack: true) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, index == article.sections.count - 1 ? 0 : 24)
                    }.background(alignment: .topLeading) {
                        if index < article.sections.count - 1 {
                            Rectangle().fill(NuriTheme.accent.opacity(0.2)).frame(width: 1)
                                .padding(.top, 36).padding(.bottom, 8).padding(.leading, 14)
                        }
                    }
                }
            }
            if !article.sections.isEmpty, let summary = article.item.summary,
               !article.sections.contains(where: { $0.body == summary }) {
                paragraph(summary)
            }
        }.modifier(CardSurface())
    }

    @ViewBuilder private func longArticle(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sourceIntro(article)
            if let first = article.sections.first, first.title == nil {
                chapterContent(first)
                    .padding(.bottom, article.item.image == nil ? 0 : 26)
            }
            if let image = article.item.image, article.sections.first?.images.contains(image) != true {
                images([image], caption: article.item.title)
            }
            VStack(spacing: 0) {
                ForEach(Array(article.sections.enumerated()), id: \.offset) { index, section in
                    if let title = section.title {
                        Divider().overlay(NuriTheme.accent.opacity(0.2))
                        chapter(section, title: title, index: index)
                    } else if index > 0 {
                        chapterContent(section).padding(.bottom, 16)
                    }
                }
                if article.sections.last?.title != nil { Divider() }
            }
            if article.sections.contains(where: { $0.title != nil }) {
                Text(language.copy("Adapt examples to your child’s age and communication skills.",
                                   "话术与图解为场景示例，请结合孩子的年龄和表达能力调整。",
                                   "話術與圖解為情境示例，請結合孩子的年齡和表達能力調整。"))
                    .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            }
        }.modifier(CardSurface())
        if let summary = article.item.summary, !article.sections.contains(where: { $0.body == summary }) {
            VStack(alignment: .leading, spacing: 16) {
                Text(language.copy("Summary", "文章小结", "文章小結")).font(NuriTheme.font(24, bold: true, serif: true))
                let lines = summary.components(separatedBy: "\n\n")
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    HStack(spacing: 8) {
                        paragraph(line)
                        if i == lines.count - 1 { citation(article.summarySources) }
                    }
                }
            }.modifier(CardSurface())
        }
    }

    private func chapter(_ section: ForYouArticle.Section, title: String, index: Int) -> some View {
        let expanded = !collapsed.contains(index)
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    if expanded { collapsed.insert(index) } else { collapsed.remove(index) }
                }
            } label: {
                HStack(spacing: 12) {
                    Text(title).font(NuriTheme.font(20, bold: true)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    NuriIcon(name: expanded ? "minus" : "plus").frame(width: 32, height: 32).background(.white.opacity(0.6), in: Circle())
                }.padding(.vertical, 8).frame(minHeight: 48)
                    .foregroundColor(NuriTheme.ink).contentShape(Rectangle()).transaction { $0.animation = nil }
            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("chapter-\(index)")
                .accessibilityValue(expanded ? language.copy("Expanded", "已展开", "已展開") : language.copy("Collapsed", "已收拢", "已收攏"))
            if expanded {
                chapterContent(section).padding(.bottom, 16).transition(.identity)
                    .accessibilityIdentifier("chapter-body-\(index)")
            }
        }
    }

    private func chapterContent(_ section: ForYouArticle.Section) -> some View {
        VStack(alignment: .leading, spacing: section.title == nil ? 20 : 16) {
            ForEach(Array(section.body.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, text in
                if text.hasPrefix("> ") || (text.hasPrefix("“") && text.hasSuffix("”")) {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1).fill(NuriTheme.accent).frame(width: 2)
                        paragraph(text.hasPrefix("> ") ? String(text.dropFirst(2)) : text).foregroundColor(NuriTheme.accent)
                    }.fixedSize(horizontal: false, vertical: true)
                } else if text.hasPrefix("## ") || text.hasPrefix("### ") || (text.hasPrefix("**") && text.hasSuffix("**") && text.count > 4) {
                    let label = text.hasPrefix("**") ? String(text.dropFirst(2).dropLast(2)) : String(text.dropFirst(text.hasPrefix("### ") ? 4 : 3))
                    Text(label).font(NuriTheme.font(18, bold: true)).lineSpacing(NuriMetrics.bodyLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                } else { paragraph(text) }
            }
            if !section.images.isEmpty { images(section.images, caption: section.title ?? item.title) }
            if !section.links.isEmpty {
                HStack(spacing: 6) {
                    if let note = section.citationCaption { paragraph(note).foregroundColor(NuriTheme.secondary) }
                    citation(section.links)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mediaGuide(_ article: ForYouArticle) -> some View {
        let video = article.item.reference.kind == .dailyVideo
        return VStack(alignment: .leading, spacing: 12) {
            guideLabel
            VStack(alignment: .leading, spacing: 16) {
                if video {
                    Button { showingOriginal = true } label: {
                        mediaImage(article.item.image, radius: 0)
                            .aspectRatio(338.0 / 250, contentMode: .fit)
                            .overlay(alignment: .bottomTrailing) {
                                if let duration = article.durationLabel {
                                    Text(duration).font(NuriTheme.font(12)).monospacedDigit()
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(.white.opacity(0.85), in: Capsule()).padding(12)
                                }
                            }
                    }.buttonStyle(StableButtonStyle())
                        .padding(.horizontal, -16).padding(.top, -16)
                        .accessibilityLabel(language.copy("Watch original", "观看原视频", "觀看原影片"))
                    mediaMetadata(article)
                } else {
                    Text(language.copy("Original podcast", "原播客", "原播客"))
                        .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                    if #available(iOS 16, *) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 14) {
                                podcastArtwork(article).frame(width: 128, height: 128)
                                mediaMetadata(article)
                            }
                            VStack(alignment: .leading, spacing: 14) {
                                podcastArtwork(article).aspectRatio(1, contentMode: .fit)
                                mediaMetadata(article)
                            }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 14) {
                            podcastArtwork(article).frame(width: 128, height: 128)
                            mediaMetadata(article)
                        }
                    }
                }
                Button { showingOriginal = true } label: {
                    HStack(spacing: 8) {
                        NuriIcon(name: "play.fill", size: 22, tint: .white)
                        Text(mediaActionTitle(article))
                    }.font(NuriTheme.font(14, bold: true)).lineLimit(1).minimumScaleFactor(0.75).foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(NuriTheme.accent, in: RoundedRectangle(cornerRadius: 24))
                }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("openOriginalMedia")
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(video ? 0.72 : 1)).clipShape(RoundedRectangle(cornerRadius: 22))
            if article.item.summary != nil || !article.sections.isEmpty {
                Text(language.copy("Key points", "本期要点", "本期要點")).font(NuriTheme.font(20, bold: true))
            }
            if let summary = article.item.summary, !article.sections.contains(where: { $0.body == summary }) {
                paragraph(summary)
            }
            ForEach(Array(article.sections.enumerated()), id: \.offset) { index, point in
                VStack(alignment: .leading, spacing: 8) {
                    if let title = point.title {
                        Text(String(format: "%02d ", index + 1) + title).font(NuriTheme.font(18, bold: true))
                    }
                    paragraph(point.body)
                    if !point.images.isEmpty { images(point.images, caption: point.title ?? article.item.title, stack: true) }
                }.padding(.bottom, 4)
            }
        }.modifier(CardSurface())
    }

    private func podcastArtwork(_ article: ForYouArticle) -> some View {
        let link = article.links.first
        let name = link?.publisher ?? link?.title?.split(separator: "\n").first.map(String.init) ?? article.item.title
        return PushArtwork(primary: article.item.image ?? link?.thumbnail, page: article.item.previewPage,
                           purpose: .cover, podcastName: name, podcastHost: article.item.source)
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private func mediaMetadata(_ article: ForYouArticle) -> some View {
        let video = article.item.reference.kind == .dailyVideo
        return VStack(alignment: .leading, spacing: video ? 16 : 8) {
            let title = article.links.first?.title ?? article.item.title
            if video {
                Text(title).font(NuriTheme.font(20, bold: true)).fixedSize(horizontal: false, vertical: true)
            } else {
                let show = article.links.first?.publisher
                let parts = title.split(separator: "\n", maxSplits: 1).map(String.init)
                let heading = show ?? parts.first ?? title
                let episode = parts.first == heading && parts.count == 2 ? parts[1] : title
                Text(heading).font(NuriTheme.font(20, bold: true)).fixedSize(horizontal: false, vertical: true)
                if heading != episode {
                    Text(episode).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let source = article.item.source ?? article.links.first?.publisher, video || source != article.links.first?.publisher {
                HStack(spacing: 8) {
                    if video {
                        if let thumbnail = article.links.first?.thumbnail {
                            mediaImage(thumbnail, radius: 14).frame(width: 28, height: 28)
                        } else {
                            Text(String(source.suffix(1))).font(NuriTheme.font(12, bold: true))
                                .frame(width: 28, height: 28).background(NuriTheme.accent.opacity(0.16), in: Circle())
                        }
                    }
                    Text(source).font(NuriTheme.font(14)).lineSpacing(4).foregroundColor(NuriTheme.secondary)
                }
            }
            if !video, let duration = article.durationLabel {
                Text(duration).font(NuriTheme.font(12)).monospacedDigit().foregroundColor(NuriTheme.secondary)
            }
        }
    }

    private func mediaActionTitle(_ article: ForYouArticle) -> String {
        if article.item.reference.kind == .dailyVideo {
            return language.copy("Watch original", "观看原视频", "觀看原影片")
        }
        return language.copy("Listen to original", "听原播客", "聽原播客") + (article.durationLabel.map { " · " + $0 } ?? "")
    }

    private func originalSheet(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            readerSheetTitle(language, article.item.reference.kind == .dailyVideo
                ? language.copy("Original video", "原视频", "原影片")
                : language.copy("Original podcast", "原播客", "原播客")) { showingOriginal = false }
            mediaMetadata(article)
            if article.sourceAvailable, let url = article.links.first?.url {
                Button { openArticleLink(url) } label: {
                    Label(mediaActionTitle(article), systemImage: "play.fill")
                        .font(NuriTheme.font()).frame(minHeight: 44)
                }.foregroundColor(NuriTheme.accent)
            } else {
                Text(language.copy("Source unavailable", "来源暂不可用", "來源暫時無法使用")).font(NuriTheme.font(14))
            }
            Spacer(minLength: 0)
        }.padding(24).background(NuriBackground()).foregroundColor(NuriTheme.ink)
            .modifier(PushSheetSize(height: 360))
    }

    private func mediaImage(_ url: URL?, radius: CGFloat, fit: Bool = false) -> some View {
        PushArtwork(primary: url, page: fit ? nil : article?.item.previewPage, purpose: .cover, fit: fit)
            .clipShape(RoundedRectangle(cornerRadius: radius))
    }

    private func openGallery(_ images: [URL], _ title: String) {
        guard !images.isEmpty else { return }
        var pages = images
        var labels: [URL: String] = [:]
        if let article, article.isReading, article.item.reference.kind == .personalized,
           article.item.reference.template != "U3" {
            var seen = Set<URL>()
            pages = ([article.item.image].compactMap { $0 } + article.sections.flatMap(\.images) + images)
                .filter { seen.insert($0).inserted }
            for section in article.sections {
                for url in section.images { labels[url] = section.title }
            }
        }
        gallery = pages
        captions = pages.map { article?.imageCaptions[$0] ?? labels[$0] ?? article?.item.title ?? title }
        galleryIndex = pages.firstIndex(of: images[0]) ?? 0
        showGallery = true
    }

    private func images(_ urls: [URL], caption: String, stack: Bool = false) -> some View {
        Button { openGallery(urls, caption) } label: {
            if stack {
                GeometryReader { geometry in
                    ZStack(alignment: .bottomTrailing) {
                        ForEach((0..<min(urls.count, 3)).reversed(), id: \.self) { index in
                            mediaImage(urls[index], radius: 16)
                                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white, lineWidth: 3))
                                .frame(width: max(0, geometry.size.width - 35), height: 152)
                                .rotationEffect(.degrees(index == 0 ? -2 : Double(index * 3)))
                                .offset(x: CGFloat(index * 18) - 16, y: CGFloat(index * 5) - 14)
                                .shadow(color: NuriTheme.ink.opacity(0.1), radius: 4, y: 3)
                        }
                        HStack(spacing: 4) {
                            Text(language.copy("\(urls.count) photos", "\(urls.count) 张", "\(urls.count) 張")).font(NuriTheme.font(12))
                            NuriIcon(name: "chevron.right", size: 20)
                        }.padding(.horizontal, 10).frame(height: 30).background(.white.opacity(0.95), in: Capsule())
                    }.frame(width: geometry.size.width, height: geometry.size.height)
                }.frame(height: 170).contentShape(Rectangle())
            } else {
                mediaImage(urls.first, radius: 24).frame(height: 251).contentShape(Rectangle())
            }
        }.buttonStyle(StableButtonStyle()).accessibilityLabel(caption).accessibilityIdentifier("openGallery")
    }

    private var galleryScreen: some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    let title = captions.indices.contains(galleryIndex) ? captions[galleryIndex] : ""
                    Text(title).font(NuriTheme.font(18, bold: true)).lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { showGallery = false } label: {
                        NuriIcon(name: "xmark", size: 24, tint: NuriTheme.ink)
                            .frame(width: 44, height: 44).background(NuriTheme.accent.opacity(0.12), in: Circle())
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("closeGallery")
                        .accessibilityLabel(language.copy("Close", "关闭", "關閉"))
                }.padding(.horizontal, 24)
                TabView(selection: $galleryIndex) {
                    ForEach(gallery.indices, id: \.self) { index in
                        mediaImage(gallery[index], radius: 16, fit: true)
                            .aspectRatio(1.5, contentMode: .fit)
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white, lineWidth: 3))
                            .padding(.horizontal, 24).tag(index)
                    }
                }
                .frame(height: max(0, min(viewport.size.height * 0.61, viewport.size.height - 104)))
                .tabViewStyle(.page(indexDisplayMode: .never)).accessibilityIdentifier("gallery")
                HStack {
                    Button { withAnimation { galleryIndex = max(0, galleryIndex - 1) } } label: {
                        NuriIcon(name: "chevron.left").frame(width: 44, height: 44)
                            .background(NuriTheme.accent.opacity(0.12), in: Circle()).contentShape(Rectangle())
                    }.disabled(galleryIndex == 0).accessibilityLabel(language.copy("Previous", "上一张", "上一張"))
                    Spacer()
                    Text("\(galleryIndex + 1) / \(gallery.count)").font(NuriTheme.font(14))
                        .monospacedDigit().accessibilityIdentifier("imageCounter")
                    Spacer()
                    Button { withAnimation { galleryIndex = min(gallery.count - 1, galleryIndex + 1) } } label: {
                        NuriIcon(name: "chevron.right").frame(width: 44, height: 44)
                            .background(NuriTheme.accent.opacity(0.12), in: Circle()).contentShape(Rectangle())
                    }.disabled(galleryIndex >= gallery.count - 1).accessibilityLabel(language.copy("Next", "下一张", "下一張"))
                }.buttonStyle(.plain).padding(.horizontal, 24)
                Spacer(minLength: 0)
            }
        }
        .foregroundColor(NuriTheme.ink)
        .background(Color(red: 1, green: 0.97, blue: 0.94).ignoresSafeArea())
        .accessibilityAction(.escape) { showGallery = false }
    }

    private func feedbackActions(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                actionIcon("doc.on.doc", label: language.copy("Copy", "复制", "複製")) {
                    UIPasteboard.general.string = article.bodyText
                    copyToken = UUID()
                }
                .accessibilityIdentifier("push-article-copy")
                actionIcon(hidden ? "hand.thumbsdown.fill" : "hand.thumbsdown", label: hidden
                           ? language.copy("Undo dislike", "取消不喜欢", "取消不喜歡")
                           : language.copy("Dislike", "不喜欢", "不喜歡")) {
                    let undo = hidden
                    update(undo ? "undo_dislike" : "dislike")
                    showingFeedback = !undo
                }
                .disabled(syncing || retryRequest != nil || (!article.allowsNewActions && !hidden))
                .accessibilityAddTraits(hidden ? [.isSelected] : [])
                .accessibilityIdentifier("push-article-dislike")
                Spacer()
                if syncing { ProgressView() }
                actionIcon(saved ? "bookmark.fill" : "bookmark", label: saved
                           ? language.copy("Remove from Saved", "取消收藏", "取消收藏") : language.saved) {
                    update(saved ? "unsave" : "save")
                }
                .disabled(syncing || retryRequest != nil || (!article.allowsNewActions && !saved))
                .accessibilityAddTraits(saved ? [.isSelected] : [])
                .accessibilityIdentifier("push-article-save")
            }
            .frame(height: 56, alignment: .top)
            feedbackStatus
        }
    }

    private var reasonSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            readerSheetTitle(language, language.copy("See fewer like this", "减少这类推荐", "減少這類推薦")) {
                showingFeedback = false
            }
            Text(language.copy("Reasons are optional", "原因选填", "原因選填"))
                .font(NuriTheme.font(14)).foregroundStyle(ForYouColor.quiet)
            ScrollView(showsIndicators: false) {
                if #available(iOS 16, *) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { reasonChoices }
                        VStack(alignment: .leading, spacing: 4) { reasonChoices }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: 4) { reasonChoices }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                feedbackStatus
            }
        }
        .padding(.horizontal, 24).padding(.top, 12)
        .foregroundStyle(ForYouColor.ink)
        .tint(ForYouColor.action)
        .background(Color.white.ignoresSafeArea())
        .accessibilityAction(.escape) { showingFeedback = false }
        .preferredColorScheme(.light)
    }

    @ViewBuilder private var reasonChoices: some View {
        reason("uninterested", language.copy("Not interested", "不感兴趣", "不感興趣"))
        reason("concern", language.copy("Concerns about content", "内容有问题", "內容有問題"))
        reason("irrelevant", language.copy("Not relevant to me", "不符合我的情况", "不符合我的情況"))
    }

    @ViewBuilder private var feedbackStatus: some View {
        if syncError {
            Button(language.copy("Couldn’t sync. Retry", "同步失败，点此重试", "同步失敗，點此重試")) {
                if let request = retryRequest { submit(request) }
                else { Task { await reloadFeedback() } }
            }.font(.footnote).disabled(syncing)
        } else if let feedbackNotice {
            Text(feedbackNotice).font(.footnote).foregroundStyle(ForYouColor.quiet)
                .accessibilityIdentifier("push-feedback-notice")
        }
    }

    private func reason(_ code: String, _ label: String) -> some View {
        Button {
            var next = reasons
            if next.contains(code) { next.remove(code) } else { next.insert(code) }
            update("set_reasons", next)
        } label: {
            Text(label).font(NuriTheme.font(14)).fixedSize()
                .padding(.horizontal, 10).frame(minHeight: 44)
                .background(reasons.contains(code) ? ForYouColor.action.opacity(0.14) : .clear, in: Capsule())
                .overlay(Capsule().stroke(reasons.contains(code) ? NuriTheme.accent.opacity(0.5) : .clear, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(StableButtonStyle())
        .accessibilityAddTraits(reasons.contains(code) ? [.isSelected] : [])
        .accessibilityIdentifier("push-reason-" + code)
        .disabled(!hidden || syncing || retryRequest != nil)
    }

    private func actionIcon(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        CompactAction(icon: icon, label: label, action: action)
    }

    private func sourceSheet(_ links: [ForYouArticle.Source]) -> some View {
        ReaderSourcesSheet(links: links, reference: item.reference, service: service) { activeSources = nil }
    }

    @MainActor private func reflect(_ history: ForYouHistory) {
        saved = history.saved.contains { $0.id == item.id }
        hidden = history.disliked?.contains(item.id) == true || history.isHidden(item.id)
        if !hidden { showingFeedback = false }
        reasons = history.reasonSets?[item.id] ?? []
        onHistoryChanged()
    }

    @MainActor private func reloadFeedback() async {
#if NURI_PUBLIC
        reflect(ForYouHistory.read(userID: userID))
#else
        do {
            let records = try await PushFeedbackClient(token: service.token).all()
            guard !Task.isCancelled else { return }
            var history = ForYouHistory.read(userID: userID)
            for record in records.reversed() { history.apply(record, known: article?.item ?? item) }
            history.persist(userID: userID)
            if !syncing { reflect(history); syncError = false; retryRequest = nil }
        } catch AlphaAPIError.unauthorized { onUnauthorized() }
        catch { if !Task.isCancelled { syncError = true } }
#endif
    }

    @MainActor private func update(_ action: String, _ selected: Set<String>? = nil) {
        let link = item.reference.link(language.code)
        let rev = ForYouHistory.read(userID: userID).revisions?[link.key] ?? 0
        submit(PushFeedbackRequest(link: link, action: action, revision: rev, reasons: selected))
    }

    @MainActor private func submit(_ request: PushFeedbackRequest) {
        guard !syncing, article?.allowsNewActions == true ||
            request.action == "unsave" || request.action == "undo_dislike" else { return }
        syncing = true
        retryRequest = nil
        syncError = false
        feedbackNotice = nil
        switch request.action {
        case "save": saved = true
        case "unsave": saved = false
        case "dislike": hidden = true
        case "undo_dislike": hidden = false; reasons = []
        case "set_reasons": reasons = request.reasons ?? []
        default: break
        }
#if NURI_PUBLIC
        // These servers have no cross-device push feedback store. Update the
        // same per-account history as the reader, including undo and reasons.
        let current = article?.item ?? item
        var history = ForYouHistory.read(userID: userID)
        history.hiddenKeys?.removeAll { $0 == item.id }
        history.saved.removeAll { $0.id == item.id }
        if saved { history.saved.insert(current, at: 0) }
        if history.disliked == nil { history.disliked = [] }
        if history.reasonSets == nil { history.reasonSets = [:] }
        if hidden {
            history.disliked?.insert(item.id)
            history.reasonSets?[item.id] = reasons
        } else {
            history.disliked?.remove(item.id)
            history.reasonSets?[item.id] = nil
        }
        history.persist(userID: userID)
        syncing = false
        reflect(history)
        if service.aiAllowed && item.reference.kind == .personalized {
            let event = ["save": "favorite", "dislike": "not_relevant"][request.action]
            if let event { Task { await service.record(item.reference, event: event) } }
        }
#else
        Task {
            defer { syncing = false }
            do {
                let record = try await PushFeedbackClient(token: service.token).submit(request)
                var history = ForYouHistory.read(userID: userID)
                history.apply(record, known: article?.item ?? item)
                history.persist(userID: userID)
                reflect(history)
            } catch AlphaAPIError.unauthorized { onUnauthorized() }
            catch AlphaAPIError.http(409, let code) {
                // A conflict is not a transient error. Never replay a stale
                // revision or suggest the user's rejected choice was applied.
                feedbackNotice = code == "PUSH_CONTENT_UNAVAILABLE"
                    ? language.copy("Source unavailable. Your change wasn't saved.", "来源暂不可用，本次操作未保存。", "來源暫時無法使用，本次操作未儲存。")
                    : language.copy("Check the latest feedback and choose again.", "请核对最新状态后重新选择。", "請核對最新狀態後重新選擇。")
                await reloadFeedback()
                reflect(ForYouHistory.read(userID: userID))
            } catch {
                reflect(ForYouHistory.read(userID: userID))
                retryRequest = request
                syncError = true
            }
        }
#endif
    }

    @MainActor private func load() async {
        loading = true
        error = nil
        let history = ForYouHistory.read(userID: userID)
        saved = history.saved.contains { $0.id == item.id }
        hidden = history.isHidden(item.id) || history.disliked?.contains(item.id) == true
        reasons = history.reasonSets?[item.id] ?? []
        defer { if !Task.isCancelled { loading = false } }
        do {
            let next = try await service.detail(item.reference)
            guard !Task.isCancelled else { return }
            article = next
            if let next, next.item.activityEnd != nil {
                // Backfill only the timing on pre-upgrade rows. Keep their ordering and cover.
                var latest = ForYouHistory.read(userID: userID)
                latest.updateActivityTime(from: next.item)
                latest.persist(userID: userID)
                onHistoryChanged()
            }
            if let next, !recordedOpen {
                recordedOpen = true
                showingPlayer = openListening && next.item.canListen
                Task { await service.record(next.item.reference, event: "card_open") }
            }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
            return
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if item.reference.kind == .localActivity,
               case AlphaAPIError.http(let status, _) = error, status == 404 || status == 410 {
                // An expired archive and revoked access are both terminal. Never
                // display cached details in place of a fresh authorization check.
                activityUnavailable = true
                var latest = ForYouHistory.read(userID: userID)
                latest.recent.removeAll { $0.id == item.id }
                latest.persist(userID: userID)
                onHistoryChanged()
            } else {
                self.error = language.copy("This content couldn’t load.", "暂时无法加载内容。", "暫時無法載入內容。")
            }
        }
        guard !Task.isCancelled else { return }
        loading = false
        await reloadFeedback()
    }
}

private struct InteractivePushKeyboard: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.scrollDismissesKeyboard(.interactively)
        } else { content }
    }
}

private struct PushSheetSize: ViewModifier {
    let height: CGFloat
    var expandsToMedium = false
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.presentationDetents([.height(height), expandsToMedium ? .medium : .large]).presentationDragIndicator(expandsToMedium ? .hidden : .visible)
        } else {
            content.background(PushSheetConfiguration())
        }
    }
}

// iOS 15 has no SwiftUI detents. Configure only the sheet containing this view.
private struct PushSheetConfiguration: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> SheetChild { SheetChild() }
    func updateUIViewController(_ uiViewController: SheetChild, context: Context) {}
    final class SheetChild: UIViewController {
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            var ancestor = parent
            while let controller = ancestor {
                if let sheet = controller.sheetPresentationController {
                    sheet.detents = [.medium(), .large()]
                    sheet.prefersGrabberVisible = true
                    break
                }
                ancestor = controller.parent
            }
        }
    }
}

private struct ForYouNavigation: View {
    let title: String
    let language: ForYouLanguage
    var onBack: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            if let onBack {
                Button(action: onBack) {
                    ForYouIcon(name: "AlphaPushBack", size: 24).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(language.copy("Back", "返回", "返回"))
            }
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .frame(minHeight: 28)
                .foregroundStyle(ForYouColor.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.leading, onBack == nil ? 24 : 14)
        .padding(.trailing, 12)
        .frame(minHeight: 44)
    }
}

private struct ForYouIcon: View {
    let name: String
    var size: CGFloat = 20

    var body: some View {
        Image(name).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true)
    }
}

private struct ForYouListenLabel: View {
    let language: ForYouLanguage

    var body: some View {
        HStack(spacing: 4) {
            ForYouIcon(name: "AlphaPushHeadphones", size: 16)
            Text(language.copy("Listen", "听全文", "聽全文"))
                .font(.system(size: 12))
                .foregroundStyle(ForYouColor.quiet)
        }
        .frame(width: 74, height: 34)
        .background(.white.opacity(0.63), in: Capsule())
    }
}

private struct ForYouBackdrop: View {
    var body: some View {
        GeometryReader { geometry in
            Image("AlphaPushBackdrop")
                .resizable()
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
        }
        .background(Color(red: 1, green: 246 / 255, blue: 239 / 255))
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct ForYouSurface: View {
    let radius: CGFloat
    var whiteOpacity = 184.0 / 255

    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(.regularMaterial)
            .overlay {
                RoundedRectangle(cornerRadius: radius).fill(.white.opacity(whiteOpacity))
            }
            .shadow(color: Color(red: 92 / 255, green: 86 / 255, blue: 98 / 255).opacity(0.18), radius: 8, y: 1)
    }
}

private enum ForYouFont {
    private static let serifName: String? = {
        guard let asset = NSDataAsset(name: "AlphaPushSerif"),
              let provider = CGDataProvider(data: asset.data as CFData),
              let font = CGFont(provider),
              let name = font.postScriptName,
              CTFontManagerRegisterGraphicsFont(font, nil) else { return nil }
        return name as String
    }()

    static func serif(_ size: CGFloat) -> Font {
        if let name = serifName { return .custom(name, fixedSize: size) }
        return .system(size: size, weight: .bold, design: .serif)
    }

    static func text(_ copy: String, size: CGFloat, lineHeight: CGFloat, weight: Font.Weight = .regular,
                     serif: Bool = false, limit: Int? = nil) -> some View {
        let nativeFont = (serif ? serifName.flatMap { UIFont(name: $0, size: size) } : nil)
            ?? .systemFont(ofSize: size, weight: weight == .bold ? .bold : .regular)
        let extra = lineHeight - nativeFont.lineHeight
        return Text(copy)
            .font(serif ? Self.serif(size) : .system(size: size, weight: weight))
            .lineSpacing(extra)
            .lineLimit(limit)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, extra / 2)
            .frame(minHeight: lineHeight, alignment: .leading)
    }
}

private struct ForYouCover: View {
    let item: ForYouItem
    var body: some View {
        PushArtwork(primary: item.image, page: item.previewPage, purpose: item.artworkPurpose)
            .saturation(item.hasEnded() ? 0 : 1)
    }
}

private enum ForYouColor {
    static let action = Color(red: 115 / 255, green: 92 / 255, blue: 132 / 255)
    static let sourcePaper = Color(red: 1, green: 250 / 255, blue: 242 / 255)
    static let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    static let quiet = Color(red: 112 / 255, green: 106 / 255, blue: 116 / 255)
    static let plum = Color(red: 73 / 255, green: 33 / 255, blue: 55 / 255)
    static let accent = Color(red: 115 / 255, green: 90 / 255, blue: 131 / 255)
    static let cream = Color(red: 252 / 255, green: 247 / 255, blue: 239 / 255)
    static let player = Color(red: 243 / 255, green: 229 / 255, blue: 214 / 255)
    static let playlistSelection = Color(red: 104 / 255, green: 68 / 255, blue: 84 / 255).opacity(33 / 255)
}

struct ForYouLanguage: Sendable {
    let code: String

    init(_ value: String) {
        let normalized = value.lowercased().replacingOccurrences(of: "_", with: "-")
        if normalized.hasPrefix("zh") {
            code = normalized.hasPrefix("zh-hant") || ["zh-tw", "zh-hk", "zh-mo"].contains(normalized) ? "zh-TW" : "zh-CN"
        } else {
            code = "en"
        }
    }

    var saved: String { copy("Saved", "收藏", "收藏") }
    var recent: String { copy("Recently recommended", "最近推荐", "最近推薦") }
    var activityEnded: String { copy("Event ended", "活动已结束", "活動已結束") }
    var pageTitle: String { copy("For You", "推送", "推送") }

    func copy(_ english: String, _ simplified: String, _ traditional: String) -> String {
        switch code {
        case "zh-CN": return simplified
        case "zh-TW": return traditional
        default: return english
        }
    }
}

private enum ForYouKind: String, CaseIterable, Codable, Sendable {
    case dailyPost = "daily_post"
    case personalized = "learning_card"
    case dailyVideo = "daily_video"
    case localActivity = "local_activity"

    var endpoint: String {
        switch self {
        case .dailyPost: return "/feed/daily-post"
        case .personalized: return "/feed/personalized"
        case .dailyVideo: return "/feed/daily-video"
        case .localActivity: return "/feed/local-activities"
        }
    }
}

private struct ForYouReference: Codable, Sendable {
    let kind: ForYouKind
    let itemID: String
    var template: String?
    var recommendationID: String?
    var sessionID: String?
    var contextDate: String?
    var category: String?
    var contentSetID: String?
    var feedRequestID: String?

    static func validID(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
    }

    static func optionalID(_ value: String?) -> String? {
        guard let value, validID(value) else { return nil }
        return value
    }

    var stableID: String {
        let prefix = kind.rawValue + ":" + itemID
        if kind == .personalized {
            return [prefix, template ?? "U2", recommendationID ?? category ?? ""].joined(separator: ":")
        }
        return prefix
    }

    func label(_ language: ForYouLanguage) -> String {
        switch kind {
        case .dailyPost: return language.copy("Quick tips", "快速短读", "快速短讀")
        case .dailyVideo: return language.copy("Video guide", "视频导读", "影片導讀")
        case .localActivity: return language.copy("Local resources", "活动与资源", "活動與資源")
        case .personalized:
            switch template {
            case "U7": return language.copy("Safety alert", "安全提醒", "安全提醒")
            case "U3": return language.copy("Podcast guide", "播客导读", "Podcast 導讀")
            default: return language.copy("Deep read", "深度图文", "深度圖文")
            }
        }
    }
}

private extension ForYouReference {
    func link(_ locale: String? = nil) -> PushContentLink {
        PushContentLink(kind: kind.rawValue, item_id: itemID, recommendation_id: recommendationID,
                        content_category: category, prepared_content_set_id: contentSetID,
                        locale: locale, feed_request_id: feedRequestID, template: template)
    }
}

private extension PushContentLink {
    var reference: ForYouReference? {
        guard let type = ForYouKind(rawValue: kind), ForYouReference.validID(item_id) else { return nil }
        return ForYouReference(kind: type, itemID: item_id, template: template,
                               recommendationID: ForYouReference.optionalID(recommendation_id),
                               category: content_category, contentSetID: ForYouReference.optionalID(prepared_content_set_id),
                               feedRequestID: ForYouReference.optionalID(feed_request_id))
    }
}

// Sleep only until an event changes state. Recheck wall time after suspension.
private func waitForActivityEnd(_ end: Date) async {
    while !Task.isCancelled {
        let remaining = end.timeIntervalSinceNow
        guard remaining > 0 else { return }
        do { try await Task.sleep(nanoseconds: UInt64(min(remaining, 86_400) * 1_000_000_000)) }
        catch { return }
    }
}

private struct ForYouItem: Identifiable, Codable, Sendable {
    let reference: ForYouReference
    let title: String
    var summary: String?
    var image: URL?
    var source: String?
    var published: Date?
    var contentLanguage: String?
    var hasNarration: Bool?
    var seenAt: Date = .now
    var previewPage: URL?
    var activityEnd: Date?
    var endedByServer: Bool?
#if !NURI_PUBLIC
    var eventSource: AlphaEventTranslations.Source?
#endif
    func hasEnded(at date: Date = .now) -> Bool {
        reference.kind == .localActivity && (endedByServer == true || (activityEnd.map { date >= $0 } ?? false))
    }
    var artworkPurpose: PushMediaPurpose { reference.kind == .localActivity ? .event : .cover }
    var id: String { reference.stableID }
    var canListen: Bool {
        reference.kind != .localActivity && reference.template != "U7" &&
            (summary?.isEmpty == false || hasNarration == true)
    }
}

private struct ForYouHistory: Codable {
    var recent: [ForYouItem] = []
    var saved: [ForYouItem] = []
    var hiddenKeys: [String]?
    var disliked: Set<String>?
    var revisions: [String: Int]?
    var reasonSets: [String: Set<String>]?

    mutating func apply(_ record: PushFeedbackRecord, known: ForYouItem? = nil) {
        let key = record.link.key
        guard let ref = record.link.reference, (revisions?[key] ?? -1) <= record.revision else { return }
        if revisions == nil { revisions = [:] }
        if disliked == nil { disliked = [] }
        if reasonSets == nil { reasonSets = [:] }
        revisions?[key] = record.revision
        let candidate = ([known].compactMap { $0 } + saved + recent).first { $0.reference.link().key == key }
        let item = candidate ?? ForYouItem(reference: ref, title: record.title ?? ref.label(ForYouLanguage(AlphaLanguage.serverCode)))
        hiddenKeys?.removeAll { $0 == item.id }
        saved.removeAll { $0.reference.link().key == key }
        if record.saved { saved.insert(item, at: 0) }
        if record.disliked { disliked?.insert(item.id); reasonSets?[item.id] = record.reasons }
        else { disliked?.remove(item.id); reasonSets?[item.id] = nil }
    }

    func isHidden(_ id: String) -> Bool { hiddenKeys?.contains(id) == true }

    static func read(userID: String) -> Self {
        guard ForYouReference.validID(userID),
              let data = UserDefaults.standard.data(forKey: "nuri.swiftAlpha.push.history.v1.\(userID)"),
              let history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return history
    }

    func persist(userID: String) {
        guard ForYouReference.validID(userID), let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: "nuri.swiftAlpha.push.history.v1.\(userID)")
    }

    mutating func updateActivityTime(from item: ForYouItem) {
        guard let end = item.activityEnd else { return }
        if let i = recent.firstIndex(where: { $0.id == item.id }) {
            recent[i].activityEnd = end
            recent[i].endedByServer = item.endedByServer
        }
        if let i = saved.firstIndex(where: { $0.id == item.id }) {
            saved[i].activityEnd = end
            saved[i].endedByServer = item.endedByServer
        }
    }

    mutating func remember(_ items: [ForYouItem]) {
        var previous = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var item in items.reversed() where !isHidden(item.id) {
            if let existing = previous[item.id] {
                if item.image == nil { item.image = existing.image }
                if item.summary == nil { item.summary = existing.summary }
                if item.source == nil { item.source = existing.source }
                item.seenAt = min(item.seenAt, existing.seenAt)
            }
            if item.activityEnd != nil { updateActivityTime(from: item) }
            previous[item.id] = item
        }
        recent = Array(previous.values.sorted {
            $0.seenAt == $1.seenAt ? $0.id < $1.id : $0.seenAt > $1.seenAt
        }.prefix(50))
    }

}

private struct ForYouArticle: Sendable {
    struct Section: Sendable {
        let title: String?
        let body: String
        var links: [Source] = []
        var images: [URL] = []
        var blockID: String?
        var citationCaption: String?
    }
    struct Source: Sendable {
        let title: String?
        let url: URL
        var publisher: String?
        var thumbnail: URL?
        var kind: String?
    }

    var item: ForYouItem
    var sections: [Section] = []
    var venue: PushVenue?
    var eventInfo: LabEventInfo?
    var recallInfo: LabRecallInfo?
    var links: [Source] = []
    var sourceAvailable = true
    var allowsNewActions: Bool { sourceAvailable && !item.hasEnded() }
    var mediaSeconds: Int?
    var readingMinutes: Int?
    var summarySources: [Source] = []
    var imageCaptions: [URL: String] = [:]
    var durationLabel: String? {
        guard let seconds = mediaSeconds, seconds > 0 else { return nil }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    var isReading: Bool { item.reference.kind != .localActivity && item.reference.template != "U7" }
    var bodyText: String {
        var seen = Set<String>()
        return ([item.title, item.summary].compactMap { $0 } + sections.flatMap { [$0.title, $0.body].compactMap { $0 } })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: "\n\n")
    }
    var narrationText: String? {
        guard isReading, item.summary?.isEmpty == false || !sections.isEmpty else { return nil }
        let text = bodyText
        return text.utf16.count <= 24_000 ? text : String(text.prefix(12_000))
    }
}

private enum ForYouRefresh: Sendable {
    case cards(ForYouKind, [ForYouItem], Bool)
    case feedback([PushFeedbackRecord])
    case history([ForYouItem])
    case failed
    case unauthorized
}

private struct ForYouService: Sendable {
    let token: String
    let language: ForYouLanguage
    let aiAllowed: Bool

#if !NURI_PUBLIC
    func narrationFile(_ text: String, locale: String, voice: AlphaVoice) async throws -> URL {
        guard aiAllowed else { throw AlphaAPIError.invalidRequest }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("alpha0-narration-\(UUID().uuidString).wav")
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    let api = AlphaAPI()
                    let first = try await api.downloadNarrationPart(text: text, locale: locale, voice: voice, part: 0, token: token)
                    try await writeNarration(to: file, beginningWith: first, text: text, locale: locale, voice: voice, api: api)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 65_000_000_000)
                    throw AlphaAPIError.timeout
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
            try Task.checkCancellation()
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private func writeNarration(to file: URL, beginningWith first: AlphaNarrationPart, text: String, locale: String,
                                voice: AlphaVoice, api: AlphaAPI) async throws {
        let writer = try AVAudioFile(forWriting: file, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1, AVSampleRateKey: 24_000,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatInt16, interleaved: true)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 32_768) else {
            throw AlphaAPIError.invalidResponse
        }
        func append(_ part: AlphaNarrationPart) throws {
            guard part.count == first.count else { throw AlphaAPIError.invalidResponse }
            let input = try AVAudioFile(forReading: part.file, commonFormat: .pcmFormatInt16, interleaved: true)
            let format = input.fileFormat.streamDescription.pointee
            guard format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 24_000, format.mChannelsPerFrame == 1,
                  format.mBitsPerChannel == 16, format.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0, input.length > 0 else {
                throw AlphaAPIError.invalidResponse
            }
            while input.framePosition < input.length {
                try Task.checkCancellation()
                try input.read(into: buffer)
                guard buffer.frameLength > 0 else { throw AlphaAPIError.invalidResponse }
                try writer.write(from: buffer)
            }
        }
        try append(first)
        for index in stride(from: 1, to: first.count, by: 2) {
            try Task.checkCancellation()
            async let next = api.downloadNarrationPart(text: text, locale: locale, voice: voice, part: index, token: token)
            if index + 1 < first.count {
                async let following = api.downloadNarrationPart(text: text, locale: locale, voice: voice, part: index + 1, token: token)
                try append(try await next)
                try append(try await following)
            } else {
                try append(try await next)
            }
        }
    }

#endif
    func record(_ reference: ForYouReference, event: String, reason: String? = nil) async {
        guard ForYouReference.validID(reference.itemID) else { return }
        struct Acknowledgement: Decodable {}
        if reference.kind == .dailyVideo || reference.kind == .dailyPost {
            let translated = ["card_open": "open", "external_resource_click": "source_click", "continue_chat": "chat"]
            guard let daily = translated[event] else { return }
            let _: Acknowledgement? = try? await AlphaAPI().send(
                reference.kind.endpoint + "/" + reference.itemID + "/events", token: token, body: ["event": daily]
            )
        } else if reference.kind == .personalized, let recommendationID = reference.recommendationID {
            var payload = ["event": event, "card_id": reference.itemID, "recommendation_id": recommendationID, "locale": language.code]
            payload["feed_request_id"] = reference.feedRequestID
            payload["content_category"] = reference.category
            payload["reason"] = reason
            let _: Acknowledgement? = try? await AlphaAPI().send("/recommendations/events", token: token, body: payload)
        }
    }

    func fetch(_ kind: ForYouKind) async -> ForYouRefresh {
        do {
            switch kind {
            case .dailyPost, .dailyVideo:
                let path = query(kind.endpoint, [("tz", TimeZone.current.identifier), ("locale", language.code)])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                let card = response.state == "ready" ? response.card.flatMap { article($0, kind: kind)?.item } : nil
                return .cards(kind, card.map { [$0] } ?? [], response.state == "pending")
            case .personalized:
                let path = query(kind.endpoint, [("count", "3"), ("presentation", "category_cards")])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                let cards = response.items?.prefix(6).compactMap { article($0, kind: kind)?.item } ?? []
                return .cards(kind, cards, response.publication_state == "preparing")
#if NURI_PUBLIC
            case .localActivity: return .cards(kind, [], false)
#else
            case .localActivity:
                let path = query(kind.endpoint, [("locale", language.code)])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                let cards = response.state == "ready" ? response.items?.prefix(6).compactMap { article($0, kind: kind)?.item } ?? [] : []
                return .cards(kind, cards, false)
#endif
            }
        } catch AlphaAPIError.unauthorized {
            return .unauthorized
        } catch {
            return .failed
        }
    }

    func availableNarrationItems(_ userID: String) async -> [ForYouItem] {
        guard aiAllowed else { return [] }
        let kinds: [ForYouKind] = [.dailyPost, .personalized, .dailyVideo]
        let found = await withTaskGroup(of: ForYouRefresh.self) { group in
            for kind in kinds { group.addTask { await fetch(kind) } }
            var groups: [ForYouKind: [ForYouItem]] = [:]
            for await result in group {
                if case .cards(let kind, let items, _) = result { groups[kind] = items }
            }
            return kinds.flatMap { groups[$0] ?? [] }
        }
        let history = ForYouHistory.read(userID: userID)
        return found.filter { $0.canListen && !history.isHidden($0.id) }
    }

    func delivered() async -> ForYouRefresh {
        do {
            let response: ForYouDeliveryList = try await AlphaAPI().get("/notifications?limit=50", token: token)
            let deliveries = Array(response.items.filter {
                ForYouKind(rawValue: $0.kind ?? "") != nil && ForYouReference.validID($0.id) && Self.stamp($0.sent_at) != nil
            }.prefix(12))
            var items: [ForYouItem] = []
            for offset in stride(from: 0, to: deliveries.count, by: 6) {
                guard !Task.isCancelled else { break }
                let batch = Array(deliveries.dropFirst(offset).prefix(6))
                try await withThrowingTaskGroup(of: ForYouItem?.self) { group in
                    for delivery in batch {
                        group.addTask { try await deliveredItem(delivery) }
                    }
                    for try await item in group {
                        if let item { items.append(item) }
                    }
                }
            }
            return .history(items)
        } catch AlphaAPIError.unauthorized {
            return .unauthorized
        } catch {
            return .history([])
        }
    }

    private func deliveredItem(_ delivery: ForYouDelivery) async throws -> ForYouItem? {
        do {
            let detail: ForYouDelivery = try await AlphaAPI().get("/notifications/\(delivery.id)", token: token)
            guard detail.id == delivery.id, let target = detail.target,
                  target.kind == delivery.kind, let kind = target.kind.flatMap(ForYouKind.init(rawValue:)),
                  let id = ForYouReference.optionalID(target.id), let sent = Self.stamp(delivery.sent_at),
                  let title = clean(target.title, limit: 360) ?? (kind == .localActivity ? clean(delivery.title, limit: 360) : nil)
            else { return nil }
#if NURI_PUBLIC
            guard kind != .localActivity else { return nil }
#endif
            return ForYouItem(reference: reference(target, kind: kind, id: id), title: title,
                             image: target.source_status == nil || target.source_status == "available"
                                ? safeURL(target.image_url) ?? safeURL(target.thumbnail_url) : nil,
                             source: clean(target.source_label), seenAt: sent,
                             previewPage: kind == .localActivity && target.event_source_verified == true &&
                                (target.source_status == nil || target.source_status == "available")
                                ? officialEventURL(target.source_url) : nil)
        } catch AlphaAPIError.unauthorized {
            throw AlphaAPIError.unauthorized
        } catch {
            return nil
        }
    }

    func detail(_ reference: ForYouReference) async throws -> ForYouArticle? {
        guard ForYouReference.validID(reference.itemID) else { return nil }
        let itemID = reference.itemID
        let card: ForYouWireCard?
        switch reference.kind {
        case .dailyPost, .dailyVideo:
            var fields: [(String, String?)] = [("locale", language.code)]
            if reference.kind == .dailyPost && aiAllowed { fields.append(("translate", "1")) }
            let path = query(reference.kind.endpoint + "/" + itemID, fields)
            let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
            card = response.state == "ready" ? response.card : nil
        case .localActivity:
#if NURI_PUBLIC
            return nil
#else
            let path = query(reference.kind.endpoint + "/" + itemID, [("locale", language.code)])
            card = try await AlphaAPI().get(path, token: token)
#endif
        case .personalized:
            let path = query("/feed/\(itemID)/detail", [
                ("session_id", reference.sessionID), ("context_created_at", reference.contextDate),
                ("recommendation_id", reference.recommendationID), ("content_category", reference.category),
                ("prepared_content_set_id", reference.contentSetID)
            ])
            card = try await AlphaAPI().get(path, token: token)
        }
        guard let card, card.id == itemID else { return nil }
        var result = article(card, kind: reference.kind, context: reference)
        if reference.kind == .dailyVideo, aiAllowed, result != nil, clean(card.summary) == nil {
            struct VideoSummary: Decodable { let summary: String? }
            if let summary: VideoSummary = try? await AlphaAPI().get(query(
                reference.kind.endpoint + "/" + itemID + "/summary", [("locale", language.code)]
            ), token: token), let synopsis = clean(summary.summary) {
                if result?.item.summary == nil {
                    result?.item.summary = synopsis
                } else if result?.item.summary != synopsis {
                    result?.sections = [.init(title: nil, body: synopsis)]
                }
                result?.item.hasNarration = true
            }
        }
        return result
    }

    private func query(_ path: String, _ fields: [(String, String?)]) -> String {
        var query = URLComponents()
        query.queryItems = fields.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
        guard let value = query.percentEncodedQuery, !value.isEmpty else { return path }
        return path + "?" + value.replacingOccurrences(of: "+", with: "%2B")
    }

    private func reference(_ card: ForYouWireCard, kind: ForYouKind, id: String) -> ForYouReference {
        let template = card.template ?? card.push_template
        let category = card.content_category.flatMap { ["authority", "featured", "case"].contains($0) ? $0 : nil }
        return ForYouReference(kind: kind, itemID: id,
            template: template.flatMap { ["U2", "U3", "U7"].contains($0) ? $0 : nil },
            recommendationID: ForYouReference.optionalID(card.recommendation_id),
            sessionID: ForYouReference.optionalID(card.related_session_id),
            contextDate: Self.stamp(card.context_created_at) == nil ? nil : card.context_created_at,
            category: category, contentSetID: ForYouReference.optionalID(card.prepared_content_set_id),
            feedRequestID: ForYouReference.optionalID(card.feed_request_id))
    }

    private func article(_ card: ForYouWireCard, kind: ForYouKind, context: ForYouReference? = nil) -> ForYouArticle? {
        guard var result = decodeArticle(card, kind: kind, context: context) else { return nil }
        // Legacy APIs omit this field. Only an explicit status gates actions.
        if let status = card.source_status { result.sourceAvailable = status == "available" }
        if kind == .dailyPost || (kind == .personalized && (result.item.reference.template ?? "U2") == "U2") {
            var indexed = [String: ForYouArticle.Source]()
            let earlier = Dictionary(result.links.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            if card.source_index != nil { result.links = [] }
            var seen = Set(result.links.map(\.url))
            for source in card.source_index ?? [] {
                guard let id = source.source_id, let url = dailyPostURL(source.url) else { continue }
                let prior = earlier[url]
                let preview = safeURL(source.thumbnail_url) ?? safeURL(source.image_url) ?? prior?.thumbnail
                let link = ForYouArticle.Source(title: clean(source.title) ?? clean(source.label) ?? prior?.title, url: url,
                                                publisher: clean(source.publisher) ?? prior?.publisher, thumbnail: preview, kind: source.kind)
                indexed[id] = link
                if seen.insert(url).inserted { result.links.append(link) }
            }
            let assets = Dictionary((card.assets ?? []).map { ($0.asset_id, $0) }, uniquingKeysWith: { first, _ in first })
            var captions: [URL: String] = [:]
            // Only attach links to a matching, explicitly bound server block.
            for i in result.sections.indices {
                let section = result.sections[i]
                let matches = (card.blocks ?? []).filter { block in
                    guard clean(block.text, limit: 24000) == section.body else { return false }
                    if let blockID = section.blockID { return block.block_id == blockID }
                    // Legacy resource guides have no inline id. Accept only an
                    // unambiguous guide in the same signed-in detail response.
                    return block.kind == "guide" && kind == .personalized
                }
                guard matches.count == 1, let block = matches.first else { continue }
                let citations = (card.citations ?? []).filter { block.citation_ids?.contains($0.citation_id) == true }
                var unique = Set<URL>()
                let links = ((block.source_ids ?? []) + citations.map(\.source_id)).compactMap { indexed[$0] }
                result.sections[i].links = links.filter { unique.insert($0.url).inserted }
                let linkedImages = (block.asset_ids ?? []).compactMap { assets[$0] }
                var seenImages = Set<URL>()
                result.sections[i].images = linkedImages.compactMap { asset in
                    guard block.source_ids?.contains(asset.source_id) == true, indexed[asset.source_id] != nil,
                          let url = safeURL(asset.url), seenImages.insert(url).inserted else { return nil }
                    if let caption = clean(asset.alt, limit: 360) { captions[url] = caption }
                    return url
                }
            }
            result.imageCaptions = captions
        }
        result.mediaSeconds = card.original_media?.duration_seconds?.value ?? card.duration_seconds?.value
        result.readingMinutes = card.reading_minutes?.value.flatMap { $0 <= 600 ? $0 : nil }
        let locales = kind == .personalized ? [card.preferred_locale, card.locale] : [card.locale]
        result.item.contentLanguage = locales.compactMap { $0 }
            .first { ["en", "zh-CN", "zh-TW"].contains($0) }
        let day = Self.dateOnly(card.day ?? "") ? Self.stamp(card.day.map { $0 + "T00:00:00Z" }) : nil
        result.item.published = Self.stamp(card.push_published_at) ?? day ?? result.item.published
        result.item.hasNarration = result.narrationText != nil
        if result.sourceAvailable {
            // Resolve only the originating page. Secondary citations are never substituted for article photos.
            if kind == .localActivity || kind == .dailyVideo || result.item.reference.template == "U3" {
                result.item.previewPage = result.links.first?.url
            } else if let page = safeURL(card.source_url), result.links.contains(where: { $0.url == page }) {
                result.item.previewPage = page
            }
        } else {
            result.item.image = nil
            result.item.previewPage = nil
            result.links = []
            result.summarySources = []
            for index in result.sections.indices {
                result.sections[index].links = []
                result.sections[index].images = []
            }
        }
        return result
    }

    private func decodeArticle(_ card: ForYouWireCard, kind: ForYouKind, context: ForYouReference?) -> ForYouArticle? {
        guard let id = ForYouReference.optionalID(card.id),
              card.isMock != true, card.is_mock != true, card.withdrawn != true,
              !["expired", "withdrawn", "unavailable", "removed", "retracted", "blocked"].contains(card.status ?? ""),
              !["expired", "withdrawn", "unavailable"].contains(card.resource_status ?? "") else { return nil }
        var ref = context ?? reference(card, kind: kind, id: id)
        if ref.kind == .personalized && ref.template == nil { ref.template = card.template ?? card.push_template }
        if kind == .personalized, card.original_media?.kind == "podcast", card.recall == nil, ref.template != "U7" { ref.template = "U3" }
        let image = safeURL(card.image_url) ?? safeURL(card.thumbnail_url)
        let source = clean(card.source_label) ?? clean(card.publisher)
        switch kind {
        case .dailyPost:
            guard let title = clean(card.headline, limit: 360),
                  ["post", "facebook_ai_summary", "summary"].contains(card.summary_source ?? "") else { return nil }
            let links = sources(card.sources, fallback: card.source_url, title: source, filter: dailyPostURL)
            let summary = clean(card.situation, limit: 750) ?? clean(card.question, limit: 360)
            var takeaways = (card.takeaways ?? []).enumerated().compactMap { i, text -> ForYouArticle.Section? in
                var piece = section(text)
                if let ids = card.takeaway_block_ids, ids.indices.contains(i) { piece?.blockID = ids[i] }
                return piece
            }
            if let caution = section(card.caution), !takeaways.isEmpty { takeaways.append(caution) }
            let fullSections = sections(card.long_form?.sections)
            guard !links.isEmpty, summary != nil || !takeaways.isEmpty || !fullSections.isEmpty else { return nil }
            let cover: URL?
            if let origin = dailyPostURL(card.source_url), let host = origin.host?.lowercased() {
                if host == "facebook.com" || host.hasSuffix(".facebook.com") || host == "fb.com" {
                    cover = socialThumbnail(card.thumbnail_url) ?? socialThumbnail(card.image_url)
                } else { cover = image }
            } else { cover = nil }
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary, image: cover, source: source,
                                                 published: Self.stamp(card.published_at)),
                                 sections: takeaways.isEmpty ? fullSections : takeaways, links: links)
        case .dailyVideo:
            guard let title = clean(card.display_title, limit: 360) ?? clean(card.title, limit: 360),
                  let videoID = card.video_id, videoID.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil,
                  let video = verifiedYouTube(card.source_url, id: videoID) else { return nil }
            let points = clean(card.key_points)
            let synopsis = clean(card.summary)
            let summary = points ?? synopsis
            var guide: [ForYouArticle.Section] = []
            if let synopsis, points != nil, synopsis != points {
                guide = [.init(title: nil, body: synopsis)]
            }
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary,
                image: URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"), source: clean(card.channel),
                published: Self.stamp(card.published_at)),
                sections: guide, links: [.init(title: clean(card.title, limit: 360) ?? title, url: video, publisher: clean(card.channel))])
        case .localActivity:
            return activity(card, reference: ref, image: image, source: source)
        case .personalized:
            return personalized(card, reference: ref, image: image, source: source)
        }
    }

    private func activity(_ card: ForYouWireCard, reference: ForYouReference, image: URL?, source: String?) -> ForYouArticle? {
        guard let title = clean(card.title, limit: 360), card.kind == "dated_event", card.event_source_verified == true,
              let event = officialEventURL(card.source_url), let start = Self.stamp(card.starts_at), let end = Self.stamp(card.ends_at),
              start < end, let venue = clean(card.venue_name), let address = clean(card.address),
              clean(card.age_label) != nil, clean(card.match_reason) != nil, let description = clean(card.description, limit: 8_000),
              let startDay = card.start_date, Self.dateOnly(startDay),
              card.end_date.map({ Self.dateOnly($0) && $0 >= startDay }) ?? true,
              clean(card.time_zone) != nil else { return nil }
        guard let tz = TimeZone(identifier: card.time_zone ?? "") else { return nil }
        let date = DateFormatter()
        date.locale = Locale(identifier: language.code)
        date.timeZone = tz
        date.dateStyle = .medium
        date.timeStyle = .short
        let details = [date.string(from: start), date.string(from: end), tz.identifier, clean(card.cost), clean(card.age_label)].compactMap { $0 }.joined(separator: "\n")
        var place = card.location.flatMap { location -> PushVenue? in
            guard location.isMock != true, clean(location.address) == address, clean(location.name) == venue else { return nil }
            return location
        } ?? PushVenue(id: reference.itemID, name: venue, address: address)
        if clean(place.detail) == nil { place.detail = clean(card.room) }
        let schedule = (card.schedule ?? []).filter { $0.isValid }
        let eventInfo = LabEventInfo(start: start, end: end, zone: tz, cost: clean(card.cost),
                                     age: clean(card.age_label), details: description,
                                     attendance: clean(card.registration_notes), needsRegistration: card.registration_required,
                                     cutoff: Self.stamp(card.registration_closes_at), schedule: schedule)
        let links: [ForYouArticle.Source] = [.init(title: source, url: event)] +
            (officialEventURL(card.registration_url).map { [.init(title: language.copy("Registration", "报名", "報名"), url: $0)] } ?? [])
        var item = ForYouItem(reference: reference, title: title, summary: clean(card.summary) ?? String(description.prefix(220)),
                              image: image, source: source, activityEnd: end, endedByServer: card.event_ended)
#if !NURI_PUBLIC
        item.eventSource = .init(id: reference.itemID, description: description, notes: eventInfo.attendance)
#endif
        return ForYouArticle(item: item,
                             sections: [.init(title: nil, body: details), .init(title: nil, body: description)], venue: place, eventInfo: eventInfo, links: links)
    }

    private func personalized(_ card: ForYouWireCard, reference: ForYouReference, image: URL?, source: String?) -> ForYouArticle? {
        let unavailable = ["urgent_suppressed", "unavailable", "consent_required"]
        guard let title = clean(card.delivery_title, limit: 360) ?? clean(card.title, limit: 360),
              !unavailable.contains(card.resource_status ?? ""), !unavailable.contains(card.research_status ?? ""),
              card.recommendation_id == nil || card.recommendation_id == reference.recommendationID else { return nil }
        let summary = clean(card.summary, limit: 1100)
        var source = source
        var links = sources((card.sources ?? []) + (card.resources ?? []), fallback: nil, title: nil)
        var details = sections(card.sections)
        if reference.template == "U7" || card.recall != nil {
            guard let recall = card.recall, recall.source_verified == true, recall.review_status == "approved",
                  recall.isMock != true, recall.is_mock != true,
                  let region = clean(recall.region), let noticeID = clean(recall.official_notice_id),
                  let updated = clean(recall.updated_at),
                  let notice = officialEventURL(recall.notice_url), let risk = clean(recall.risk),
                  let product = clean(recall.product_name), let manufacturer = clean(recall.manufacturer),
                  let model = recall.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty,
                  let status = clean(recall.status),
                  !["withdrawn", "expired", "retracted", "pending", "unavailable", "removed"].contains(status.lowercased()),
                  let batches = recall.batches, !batches.isEmpty,
                  batches.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  let steps = recall.action_steps, !steps.isEmpty,
                  steps.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
            // Preserve identifiers as strings, including leading zeroes.
            let recallInfo = LabRecallInfo(region: region, noticeID: noticeID, updated: updated,
                                           product: product, manufacturer: manufacturer, model: model, status: status,
                                           batches: batches, steps: steps)
            details = [.init(title: product, body: [region, noticeID, updated, manufacturer, model, status, batches.joined(separator: ", ")].joined(separator: "\n"))] + steps.compactMap { section($0) }
            links = [.init(title: product, url: notice)]
            if let action = officialEventURL(recall.action_url) { links.append(.init(title: language.copy("Recall instructions", "召回处理说明", "召回處理說明"), url: action)) }
            var recallReference = reference
            recallReference.template = "U7"
            return ForYouArticle(item: ForYouItem(reference: recallReference, title: title, summary: risk, image: image, source: source),
                                 sections: details, recallInfo: recallInfo, links: links)
        }
        if reference.template == "U3" || card.original_media?.kind == "podcast" {
            guard let original = card.original_media, original.kind == "podcast", original.source_verified == true,
                  let url = safeURL(original.url), let episode = clean(original.title), clean(original.publisher) != nil else { return nil }
            source = clean(original.publisher)
            links = [.init(title: episode, url: url, publisher: source)] + links.filter { $0.url != url }
        }
        if details.isEmpty {
            if card.is_dynamic_research_card != true, let body = clean(card.body, limit: 24_000), body != summary {
                details += body.components(separatedBy: "\n\n").compactMap { section($0) }
            }
            details += (card.resources ?? []).prefix(16).compactMap { resource in
                guard safeURL(resource.url) != nil else { return nil }
                return section(resource.chinese_guide, title: resource.title)
            }
        }
        guard !links.isEmpty || !details.isEmpty else { return nil }
        return ForYouArticle(item: ForYouItem(reference: reference, title: title, summary: summary, image: image, source: source),
                             sections: details, links: links)
    }

    private func section(_ body: String?, title: String? = nil) -> ForYouArticle.Section? {
        clean(body, limit: 24_000).map { .init(title: clean(title), body: $0) }
    }

    private func sections(_ values: [ForYouWireSection]?) -> [ForYouArticle.Section] {
        (values ?? []).prefix(50).compactMap { value in
            var piece = section(value.body ?? value.text, title: value.title)
            piece?.blockID = value.push_block_id
            piece?.citationCaption = clean(value.citation_caption, limit: 360)
            return piece
        }
    }

    private func sources(
        _ values: [ForYouWireSource]?,
        fallback: String?,
        title: String?,
        filter: ((String?) -> URL?)? = nil
    ) -> [ForYouArticle.Source] {
        let validate = filter ?? safeURL
        var seen = Set<URL>()
        let verified = (values ?? []).prefix(25).compactMap { item -> ForYouArticle.Source? in
            guard let url = validate(item.url), seen.insert(url).inserted else { return nil }
            return .init(title: clean(item.title) ?? clean(item.label), url: url,
                         publisher: clean(item.publisher), thumbnail: safeURL(item.thumbnail_url) ?? safeURL(item.image_url), kind: item.kind)
        }
        if verified.isEmpty, let url = validate(fallback) { return [.init(title: title, url: url)] }
        return verified
    }

    private func clean(_ value: String?, limit: Int = 2_000) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return String(value.prefix(limit))
    }

    private func safeURL(_ value: String?) -> URL? {
        guard let value, value.utf8.allSatisfy({ $0 > 32 && $0 != 127 && $0 != 92 }),
              let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let rawHost = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return nil }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let privateSuffixes = ["localhost", "local", "internal", "lan", "home", "example.org", "example.com", "example.net"]
        guard host.contains("."), !host.contains(":"),
              host.range(of: "^[0-9.]+$", options: .regularExpression) == nil,
              !privateSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        let credentialNames = ["access_token", "refresh_token", "authorization", "password", "api_key", "apikey", "jwt"]
        guard parts.queryItems?.contains(where: { credentialNames.contains($0.name.lowercased()) }) != true else { return nil }
        return parts.url
    }

    private func dailyPostURL(_ value: String?) -> URL? {
        guard let source = safeURL(value), let parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return nil }
        guard host == "facebook.com" || host == "fb.com" || host.hasSuffix(".facebook.com") else { return source }
        let path = parts.path.hasSuffix("/") ? String(parts.path.dropLast()) : parts.path
        let postID = "(?:[0-9]+|pfbid[A-Za-z0-9_-]+)"
        let direct = [
            "^/groups/[^/]+/(?:posts|permalink)/" + postID + "$",
            "^(?:/[^/]+)?/(?:posts?|videos)/(?:[^/]+/)?" + postID + "$",
            "^/(?:share/[pvr]/[A-Za-z0-9_-]+|reel/[0-9]+)$"
        ]
        if direct.contains(where: { path.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }) { return source }
        let queryIDs = ["permalink.php": "story_fbid", "story.php": "story_fbid", "photo": "fbid", "photo.php": "fbid", "watch": "v"]
        guard let key = queryIDs[String(path.lowercased().dropFirst())],
              let id = parts.queryItems?.first(where: { $0.name == key })?.value,
              id.range(of: key == "v" ? "^[0-9]+$" : "^" + postID + "$", options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return source
    }

    private func socialThumbnail(_ value: String?) -> URL? {
        guard let value, value.count <= 4096, let url = safeURL(value), let host = url.host?.lowercased(),
              ["fbcdn.net", "cdninstagram.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              ["jpg", "jpeg", "png", "webp", "avif", "gif"].contains(url.pathExtension.lowercased()) else { return nil }
        let furniture = #"avatar|profile[\s_-]*(?:picture|photo|image)|favicon|\blogo\b|\bicon\b|(?:^|[/_.-])(?:emojis?|reactions?|stickers?|placeholders?|badges?)(?=[/_.-]|$)|/t\d+(?:\.\d+)*-(?:1|19)/"#
        return url.path.range(of: furniture, options: [.regularExpression, .caseInsensitive]) == nil ? url : nil
    }

    private func officialEventURL(_ value: String?) -> URL? {
        guard let url = safeURL(value), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let generic = parts.path.range(of: "^/(?:|events?|calendar|programs?|activities?|visit|home|index\\.html)/?$", options: [.regularExpression, .caseInsensitive]) != nil || parts.path.isEmpty
        let names = ["eventid", "event_id", "eid", "registrationid", "registration_id", "sessionid", "session_id", "id"]
        let hasID = parts.queryItems?.contains { names.contains($0.name.lowercased()) && clean($0.value) != nil } ?? false
        return generic && !hasID ? nil : url
    }

    private func verifiedYouTube(_ value: String?, id: String) -> URL? {
        guard let url = safeURL(value), let host = url.host?.lowercased() else { return nil }
        let segments = url.path.split(separator: "/").map(String.init)
        if host == "youtu.be" { return segments.first == id ? url : nil }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        if let first = segments.first, ["shorts", "live", "embed"].contains(first), segments.dropFirst().first == id { return url }
        guard url.path == "/watch" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "v" && $0.value == id } == true ? url : nil
    }

    private static func stamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        let parser = ISO8601DateFormatter()
        let needsOffset = value.range(of: "(?:Z|[+-][0-9]{2}:[0-9]{2})$", options: .regularExpression) == nil
        let normalized = needsOffset ? value + "Z" : value
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: normalized) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: normalized)
    }

    private static func dateOnly(_ value: String) -> Bool {
        guard value.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return false }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withFullDate]
        guard let date = parser.date(from: value) else { return false }
        return parser.string(from: date) == value
    }
}

private struct ForYouEnvelope: Decodable {
    let state: String?
    let card: ForYouWireCard?
    let items: [ForYouWireCard]?
    let publication_state: String?
}

private struct ForYouDelivery: Decodable, Sendable {
    let id: String
    let kind: String?
    let sent_at: String?
    let title: String?
    let target: ForYouWireCard?
}

private struct ForYouDeliveryList: Decodable {
    let items: [ForYouDelivery]
}

private struct ForYouWireSection: Decodable, Sendable {
    let citation_caption: String?
    let push_block_id: String?
    let title: String?
    let body: String?
    let text: String?
}

private struct ForYouWireSource: Decodable, Sendable {
    let kind: String?
    let source_id: String?
    let publisher: String?
    let thumbnail_url: String?
    let image_url: String?
    let url: String?
    let title: String?
    let label: String?
    let chinese_guide: String?
}

// Optional timing hints may arrive as seconds, fractional seconds or decimal strings.
private struct PushTimeHint: Decodable, Sendable {
    let value: Int?
    init(from decoder: Decoder) throws {
        let box = try decoder.singleValueContainer()
        let number = (try? box.decode(Double.self)) ?? (try? box.decode(String.self)).flatMap(Double.init)
        if let number, number.isFinite, number >= 1, number <= 86400 { value = Int(number) }
        else { value = nil }
    }
}

private struct ForYouWireCard: Decodable, Sendable {
    struct LongForm: Decodable, Sendable {
        let sections: [ForYouWireSection]?
    }
    struct Recall: Decodable, Sendable {
        let source_verified: Bool?
        let isMock: Bool?
        let is_mock: Bool?
        let official_notice_id, region, updated_at, review_status: String?
        let notice_url: String?
        let action_url: String?
        let risk: String?
        let product_name: String?
        let manufacturer: String?
        let model: String?
        let status: String?
        let batches: [String]?
        let action_steps: [String]?
    }
    struct OriginalMedia: Decodable, Sendable {
        let duration_seconds: PushTimeHint?
        let kind: String?
        let source_verified: Bool?
        let url: String?
        let title: String?
        let publisher: String?
    }

    let id: String?
    let kind: String?
    let title: String?
    let headline: String?
    let display_title: String?
    let reading_minutes: PushTimeHint?
    let delivery_title: String?
    let summary: String?
    let source_label: String?
    let locale: String?
    let preferred_locale: String?
    let published_at: String?
    let push_published_at: String?
    let day: String?
    let source_url: String?
    let image_url: String?
    let thumbnail_url: String?
    let publisher: String?
    let summary_source: String?
    let situation: String?
    let question: String?
    let takeaways: [String]?
    let takeaway_block_ids: [String?]?
    let key_points: String?
    let channel: String?
    let video_id: String?
    let template: String?
    let push_template: String?
    let recommendation_id: String?
    let feed_request_id: String?
    let related_session_id: String?
    let context_created_at: String?
    let content_category: String?
    let prepared_content_set_id: String?
    struct Block: Decodable, Sendable {
        let block_id: String
        let kind: String?
        let text: String
        let source_ids: [String]?
        let citation_ids: [String]?
        let asset_ids: [String]?
    }
    struct Citation: Decodable, Sendable {
        let citation_id: String
        let source_id: String
        let url: String?
        let title: String?
    }
    let source_index: [ForYouWireSource]?
    let blocks: [Block]?
    let citations: [Citation]?
    let location: PushVenue?
    let isMock: Bool?
    let event_source_verified: Bool?
    let starts_at: String?
    let ends_at: String?
    let event_ended: Bool?
    let start_date: String?
    let end_date: String?
    let venue_name: String?
    let address: String?
    let age_label: String?
    let match_reason: String?
    let time_zone: String?
    let description: String?
    let cost: String?
    let registration_url: String?
    let registration_required: Bool?
    let registration_notes: String?
    let registration_closes_at: String?
    let room: String?
    let schedule: [LabEventInfo.Step]?
    let resource_status: String?
    let research_status: String?
    let body: String?
    let is_dynamic_research_card: Bool?
    let sections: [ForYouWireSection]?
    let sources: [ForYouWireSource]?
    let resources: [ForYouWireSource]?
    let long_form: LongForm?
    let recall: Recall?
    let original_media: OriginalMedia?
    let duration_seconds: PushTimeHint?
    struct Asset: Decodable, Sendable {
        let asset_id, url, source_id, alt: String
    }
    let assets: [Asset]?
    let source_status: String?
    let status: String?
    let guide_scope: String?
    let withdrawn: Bool?
    let is_mock: Bool?
    let caution: String?
}

private struct LabEventInfo: Sendable {
    struct Step: Decodable, Sendable {
        let time: String
        let title: String
        var isValid: Bool {
            time.range(of: #"^(?:[01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil &&
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    let start, end: Date
    let zone: TimeZone
    let cost, age: String?
    var details: String
    var attendance: String?
    let needsRegistration: Bool?
    let cutoff: Date?
    let schedule: [Step]

    func label(_ date: Date, _ format: String, _ language: ForYouLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.code)
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    var sameDay: Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.isDate(start, inSameDayAs: end)
    }

    func timeRange(_ language: ForYouLanguage) -> String {
        label(start, "HH:mm", language) + "–" + label(end, sameDay ? "HH:mm" : "yyyy.MM.dd HH:mm", language)
    }

    func timeline(_ language: ForYouLanguage) -> [Step] {
        if !schedule.isEmpty { return schedule }
        return [
            Step(time: label(start, "HH:mm", language), title: language.copy("Starts", "活动开始", "活動開始")),
            Step(time: label(end, "HH:mm", language), title: [language.copy("Ends", "活动结束", "活動結束"),
                                                              sameDay ? nil : label(end, "yyyy.MM.dd", language)].compactMap { $0 }.joined(separator: " · "))
        ]
    }

    var registrationOpen: Bool { Date.now < min(cutoff ?? start, start) }
}

private struct LabRecallInfo: Sendable {
    let region, noticeID, updated, product, manufacturer, model, status: String
    let batches, steps: [String]

    // Never infer safety from a mismatch. Compare full codes, not prefixes or numeric values.
    func matches(_ enteredModel: String, _ enteredBatch: String) -> Bool {
        func normalized(_ code: String) -> String {
            code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }
        let productCode = normalized(enteredModel)
        let batchCode = normalized(enteredBatch)
        return !productCode.isEmpty && !batchCode.isEmpty && normalized(model) == productCode
            && batches.contains { normalized($0) == batchCode }
    }
}

private enum LabResourceStyle {
    static let paper = Color(red: 0.988, green: 0.961, blue: 0.910)
    static let warning = Color(red: 0.651, green: 0.200, blue: 0.169)
    static let ink = Color(red: 0.220, green: 0.180, blue: 0.220)
    static let secondary = Color(red: 0.478, green: 0.431, blue: 0.459)
}

private struct LabResourceContent: View {
    let article: ForYouArticle
    let language: ForYouLanguage
    let showSources: ([ForYouArticle.Source]) -> Void
    let openSource: (URL) -> Void
    let showGallery: ([URL], String) -> Void
    @State private var presenting = false

    private var actionURL: URL? {
        guard article.sourceAvailable else { return nil }
        return article.links.dropFirst().first?.url ?? article.links.first?.url
    }
    private var c: (String, String, String) -> String { language.copy }

    var body: some View {
        VStack(spacing: 16) {
            if let event = article.eventInfo { eventCards(event) }
            else if let recall = article.recallInfo { recallCards(recall) }
            else { Text(c("Details unavailable", "详情暂不可用", "詳情暫不可用")).modifier(CardSurface()) }
        }
        .sheet(isPresented: $presenting) {
            NavigationView {
                ScrollView {
                    if let event = article.eventInfo {
                        booking(event)
                    } else if let recall = article.recallInfo {
                        LabRecallCheck(recall: recall, language: language, action: actionURL, openSource: openSource)
                    }
                }
                .background(NuriBackground()).foregroundColor(NuriTheme.ink)
                .navigationTitle(article.eventInfo != nil ? c("Event registration", "活动预约", "活動預約") :
                                    c("Recall registration", "召回登记", "召回登記"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(c("Close", "关闭", "關閉")) { presenting = false }
                            .font(NuriTheme.font(14)).frame(minHeight: NuriMetrics.hitSize)
                    }
                }
            }.navigationViewStyle(.stack).tint(NuriTheme.accent)
        }
    }

    @State private var poster: UIImage?
    @State private var zoomPoster = false

    private func artwork(radius: CGFloat) -> some View {
        Button { zoomPoster = poster != nil } label: {
            PushArtwork(primary: article.item.image, page: article.item.previewPage, purpose: article.item.artworkPurpose,
                        onImage: { poster = $0 })
                .saturation(article.item.hasEnded() ? 0 : 1)
                .clipShape(RoundedRectangle(cornerRadius: radius)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(poster == nil)
        .accessibilityLabel(c("View image", "查看配图", "查看配圖"))
        .accessibilityIdentifier("push-poster")
        .fullScreenCover(isPresented: $zoomPoster) {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button { zoomPoster = false } label: {
                        Text(c("Close", "关闭", "關閉")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("closePoster")
                }.padding(.horizontal, 16)
                if let poster {
                    Image(uiImage: poster).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .saturation(article.item.hasEnded() ? 0 : 1)
                }
            }.background(NuriBackground()).foregroundColor(NuriTheme.ink)
                .accessibilityAction(.escape) { zoomPoster = false }
        }
    }

    private func eventCards(_ event: LabEventInfo) -> some View {
        VStack(spacing: 20) {
            LabTicketCard {
                VStack(alignment: .leading, spacing: 12) {
                    if article.item.hasEnded() {
                        Text(language.activityEnded)
                            .font(NuriTheme.font(16, bold: true)).foregroundColor(ForYouColor.accent)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("activity-ended")
                    }
                    artwork(radius: 20).aspectRatio(338.0 / 259, contentMode: .fit)
                    HStack(alignment: .center) {
                        Text(event.label(event.start, "MM.dd", language)).font(NuriTheme.font(48, bold: true)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                        Spacer()
                        Text(event.label(event.start, "yyyy · EEE", language) + "\n" + event.timeRange(language))
                            .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(NuriTheme.secondary)
                            .frame(maxWidth: 150, alignment: .leading)
                    }.padding(.vertical, -9)
                    Text(article.item.title).font(NuriTheme.font(32, bold: true, serif: true)).foregroundColor(NuriTheme.title)
                        .lineSpacing(0)
                        .fixedSize(horizontal: false, vertical: true)
                    Text([article.venue?.name, event.age].compactMap { $0 }.joined(separator: "\n"))
                        .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(NuriTheme.secondary)
                }
            } lower: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        if let cost = event.cost { Text(cost).font(NuriTheme.font(30)).foregroundColor(NuriTheme.title) }
                        Spacer(minLength: 0)
                        if !article.item.hasEnded(), let required = event.needsRegistration {
                            Text(required ? c("Registration required", "需提前报名", "需提前報名") :
                                            c("No registration required", "无需报名", "無需報名"))
                                .font(NuriTheme.font(12)).lineSpacing(NuriMetrics.bodyLineSpacing).foregroundColor(NuriTheme.secondary)
                        }
                    }
                    if actionURL != nil {
                        if !article.item.hasEnded() && event.needsRegistration != false && event.registrationOpen && article.links.count > 1 {
                            LabResourceButton(title: c("Register", "预约参加", "預約參加")) { presenting = true }
                        } else if let source = article.links.first {
                            LabResourceButton(title: c("View organizer details", "查看主办方详情", "查看主辦方詳情")) { openSource(source.url) }
                        }
                    }
                    if !article.item.hasEnded(), let cutoff = event.cutoff {
                        Text(c("Registration closes ", "报名截止 ", "報名截止 ") + event.label(cutoff, "yyyy.MM.dd HH:mm z", language))
                            .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                    }
                }
            }
            LabTicketCard {
                VStack(alignment: .leading, spacing: 12) {
                    heading(c("Schedule", "活动安排", "活動安排"))
                    LabEventScheduleTimeline(steps: event.timeline(language))
                    Text(event.details).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if let venue = article.venue {
                        heading(c("Location", "地点", "地點"))
                        PushMapCard(venue: venue, language: language.code).id(venue.id)
                    }
                    if let attendance = event.attendance {
                        heading(c("Before you go", "参加须知", "參加須知"))
                        Text(attendance).textSelection(.enabled)
                    }
                }
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(LabResourceStyle.ink)
            } lower: {
                VStack(alignment: .leading, spacing: 8) {
                    if let source = article.item.source {
                        Text(c("Source  ", "来源  ", "來源  ") + source)
                            .font(NuriTheme.font(12)).lineSpacing(NuriMetrics.bodyLineSpacing).foregroundColor(NuriTheme.secondary)
                    }
                    sourceLink(c("Event page", "活动原文", "活動原文"))
                }
            }
        }
    }

    private func booking(_ event: LabEventInfo) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(article.item.title.replacingOccurrences(of: "\n", with: c(" ", "", "")))
                .font(NuriTheme.font(24, bold: true, serif: true))
            Text(event.label(event.start, "yyyy.MM.dd · ", language) + event.timeRange(language) + " · " +
                 event.zone.identifier + "\n" + (article.venue?.name ?? ""))
                .font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing)
            Text(c("Plan here, then book on the organizer’s website. Nuri sends no details and reserves no places.",
                   "仅做计划 · 名额与预约以主办方为准",
                   "僅做計畫 · 名額與預約以主辦方為準"))
                .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            LabEventPlan(event: event, language: language, action: actionURL, openSource: openSource)
        }.padding(20)
    }

    private func recallCards(_ recall: LabRecallInfo) -> some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(recall.status).font(NuriTheme.font(12)).foregroundColor(LabResourceStyle.warning)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .frame(minWidth: 112, minHeight: 28, alignment: .leading)
                        .background(LabResourceStyle.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    Spacer()
                    Text(recall.updated).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                }
                Text(article.item.title).font(NuriTheme.font(28, bold: true)).fixedSize(horizontal: false, vertical: true)
                if let risk = article.item.summary {
                    Text(risk).font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing).textSelection(.enabled)
                }
                HStack(spacing: 16) {
                    artwork(radius: 12).frame(width: 106, height: 106)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recall.manufacturer).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                        Text(recall.product).font(NuriTheme.font(18, bold: true))
                        Text(recall.region).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(NuriTheme.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.modifier(CardSurface(radius: 24))
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(c("Check your product", "核对你的产品", "核對你的產品"))
                identityRow(c("Model", "产品型号", "產品型號"), value: recall.model)
                identityRow(c("Batches", "召回批次", "召回批次"), value: recall.batches.joined(separator: "\n"))
                identityRow(c("Region", "适用地区", "適用地區"), value: recall.region)
                LabResourceButton(title: c("Check model and batch", "核对型号和批次", "核對型號與批次"),
                                  color: LabResourceStyle.warning) { presenting = true }
                    .disabled(!article.sourceAvailable)
            }.modifier(CardSurface(radius: 24))
            VStack(alignment: .leading, spacing: 16) {
                sectionTitle(c("Next steps", "接下来怎么做", "接下來怎麼做"))
                ForEach(Array(recall.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 14) {
                        Text(String(format: "%02d", index + 1)).font(NuriTheme.font(18))
                            .foregroundColor(LabResourceStyle.warning).frame(width: 28)
                        Text(step).font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
            }.modifier(CardSurface(radius: 24))
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle(c("Latest notice", "最新进展", "最新進展"))
                Text(recall.updated + "   " + recall.status).font(NuriTheme.font(16, bold: true)).lineSpacing(NuriMetrics.bodyLineSpacing)
                Text(c("Notice ID  ", "通知编号  ", "通知編號  ") + recall.noticeID).font(NuriTheme.font(12))
                    .lineSpacing(NuriMetrics.bodyLineSpacing).foregroundColor(NuriTheme.secondary).textSelection(.enabled)
                sourceLink(c("Official notice", "召回原文", "召回原文"))
            }.modifier(CardSurface(radius: 24))
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(NuriTheme.font(24, bold: true, serif: true))
            .frame(minHeight: 32, alignment: .leading).accessibilityAddTraits(.isHeader)
    }

    private func sectionTitle(_ title: String) -> some View { Text(title).font(NuriTheme.font(20, bold: true)) }

    private func identityRow(_ title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(title).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                .foregroundColor(NuriTheme.secondary).frame(width: 72, alignment: .leading)
            Text(value).font(NuriTheme.font(18, bold: true)).lineSpacing(NuriMetrics.captionLineSpacing)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func sourceLink(_ title: String) -> some View {
        if let source = article.links.first, article.sourceAvailable {
            HStack(spacing: 8) {
                CitationPill(count: 1, primary: source.thumbnail, page: source.url) { showSources([source]) }
                Button(title) { showSources([source]) }.font(NuriTheme.font(12)).frame(minHeight: NuriMetrics.hitSize)
            }.foregroundColor(NuriTheme.secondary).buttonStyle(StableButtonStyle())
        }
    }
}

// Booking plans exist only for the lifetime of the presentation. Cost is free-form
// in the current feed. Accept a single, explicit per-group price and ISO currency
// only; neither the venue's country nor a currency symbol identifies a unit price.
private struct LabEventPlan: View {
    let event: LabEventInfo
    let language: ForYouLanguage
    let action: URL?
    let openSource: (URL) -> Void

    @State private var groups = 1
    @State private var acknowledged = false
    @State private var expired = false
    private var c: (String, String, String) -> String { language.copy }

    static func estimate(_ cost: String, groups: Int) -> String? {
        guard groups > 0, cost.count < 64 else { return nil }
        let unit = cost.trimmingCharacters(in: .whitespacesAndNewlines)
        let price: String
        if unit.hasPrefix("每组") || unit.hasPrefix("每組") {
            price = String(unit.dropFirst(2))
        } else if let suffix = ["/组", "/組", "/group", " per group"].first(where: { unit.hasSuffix($0) }) {
            price = String(unit.dropLast(suffix.count))
        } else { return nil }
        let fields = price.split(separator: " ")
        guard fields.count == 2 else { return nil }
        let code = String(fields[0])
        let digits = String(fields[1])
        guard NSLocale.commonISOCurrencyCodes.contains(code),
              digits.range(of: #"^[0-9]{1,9}(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
              let amount = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return code + " " + NSDecimalNumber(decimal: amount * Decimal(groups)).stringValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Stepper(value: $groups, in: 1...Int.max) {
                Text(c(groups == 1 ? "1 group" : "\(groups) groups", "计划参加 \(groups) 组", "計畫參加 \(groups) 組"))
                    .font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing)
            }.accessibilityIdentifier("eventGroupCount")
            if let age = event.age { Text(age).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary) }
            if let cost = event.cost {
                let total = Self.estimate(cost, groups: groups)
                if total != nil { Text(cost).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary) }
                HStack(alignment: .firstTextBaseline) {
                    Text(total == nil ? c("Cost", "费用", "費用") : c("Estimated total", "预计合计", "預計合計"))
                    Spacer()
                    Text(total ?? cost).bold().monospacedDigit().multilineTextAlignment(.trailing)
                }.font(NuriTheme.font(20))
            }
            Text(event.attendance ?? c("Check the group size, availability and final cost with the organizer.",
                                       "每组人数、名额和实际费用，请向主办方确认。",
                                       "每組人數、名額和實際費用，請向主辦方確認。"))
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(NuriTheme.secondary)
            Toggle(c("I’ve read the participation notes", "我已阅读参加须知", "我已閱讀參加須知"), isOn: $acknowledged)
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                .accessibilityIdentifier("eventNotesRead")
            if let action, event.registrationOpen && !expired {
                LabResourceButton(title: c("Open registration", "前往主办方预约", "前往主辦方預約")) {
                    if event.registrationOpen { openSource(action) } else { expired = true }
                }.disabled(!acknowledged).accessibilityIdentifier("confirmEventBooking")
            } else {
                Text(c("Registration is unavailable.", "当前无法预约。", "目前無法預約。"))
                    .font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
            }
        }.modifier(CardSurface())
    }
}

private struct LabRecallCheck: View {
    let recall: LabRecallInfo
    let language: ForYouLanguage
    let action: URL?
    let openSource: (URL) -> Void

    @State private var model = ""
    @State private var batch = ""
    @State private var checked = false
    @FocusState private var editing: Bool

    private var c: (String, String, String) -> String { language.copy }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(recall.product).font(NuriTheme.font(24, bold: true))
            Text(c("The issuer handles registration. Your entries stay on this device.",
                   "型号和批次仅在本机核对。请在官方页面办理登记。", "型號和批次僅在本機核對。請在官方頁面辦理登記。"))
                .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            VStack(alignment: .leading, spacing: 12) {
                Text(c("Check model and batch", "核对型号和批次", "核對型號與批次")).font(NuriTheme.font(20, bold: true))
                Text(c("Region  ", "适用地区  ", "適用地區  ") + recall.region)
                    .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                input(c("Model", "产品型号", "產品型號"), value: $model)
                input(c("Batch", "生产批次", "生產批次"), value: $batch)
                LabResourceButton(title: c("Check model and batch", "核对型号和批次", "核對型號與批次"),
                                  color: LabResourceStyle.warning) { editing = false; checked = true }
                    .disabled(model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              batch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("checkRecallBatch")
                if checked {
                    Text(recall.matches(model, batch)
                         ? c("The model and batch match. Check the region and full official notice.",
                             "型号和批次匹配，请核对适用地区和完整官方通知。", "型號和批次匹配，請核對適用地區和完整官方通知。")
                         : c("These codes do not match. Recheck the label. This does not establish that the product is safe.",
                             "未匹配本通知列出的型号与批次。请再次核对标签，不能据此判断产品是否安全。",
                             "未匹配本通知列出的型號與批次。請再次核對標籤，不能據此判斷產品是否安全。"))
                        .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(LabResourceStyle.warning)
                }
            }.modifier(CardSurface())
            if checked && recall.matches(model, batch) {
                LabRecallMaterials(language: language, action: action, openSource: openSource) {
                    editing = false
                    checked = false
                    model = ""
                    batch = ""
                }
            }
        }.padding(20).toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(c("Done", "完成", "完成")) { editing = false }
            }
        }
    }

    private func input(_ title: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing).foregroundColor(NuriTheme.secondary)
            TextField(title, text: value).font(NuriTheme.font(18)).textInputAutocapitalization(.characters).disableAutocorrection(true)
                .padding(12).frame(minHeight: 48).background(.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                .focused($editing).onChange(of: value.wrappedValue) { _ in checked = false }
        }
    }
}

// Only this matched, on-screen form owns the thumbnails. Leaving the form,
// changing the checked codes or clearing it discards its local state.
private struct LabRecallMaterials: View {
    private enum Photo: String, Identifiable {
        case product, label
        var id: String { rawValue }
    }
    let language: ForYouLanguage
    let action: URL?
    let openSource: (URL) -> Void
    let clearForm: () -> Void

    @State private var picker: Photo?
    @State private var previews = [Photo: UIImage]()
    @State private var stoppedUsing = false
    @State private var loading: Progress?
    @State private var requestID: UUID?
    @State private var photoError = false
    private var c: (String, String, String) -> String { language.copy }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(c("Registration materials", "登记资料", "登記資料")).font(NuriTheme.font(20, bold: true))
            Text(c("Optional previews only. Nuri won’t upload or save photos. Enter your details on the official site.",
                   "照片仅供本次预览，可不选。Nuri 不上传、不保存，请在官方页面办理登记。",
                   "照片僅供本次預覽，可不選。Nuri 不上傳、不儲存，請在官方頁面辦理登記。"))
                .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            photo(.product, c("Product", "产品全貌", "產品全貌"))
            photo(.label, c("Model and batch label", "型号与批次标签", "型號與批次標籤"))
            if loading != nil { ProgressView() }
            if photoError {
                Text(c("Couldn’t load this photo. Choose another one.", "无法读取，请换一张照片。", "無法讀取，請換一張照片。"))
                    .font(NuriTheme.font(14)).foregroundColor(LabResourceStyle.warning)
            }
            Toggle(c("I’ve stopped using this product and put it out of children’s reach.",
                     "已停止使用，并将产品放到儿童无法接触处", "已停止使用，並將產品放到兒童無法接觸處"), isOn: $stoppedUsing)
                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
            if let action {
                LabResourceButton(title: c("Open official instructions", "前往官方页面办理", "前往官方頁面辦理"),
                                  color: LabResourceStyle.warning) { openSource(action) }
                    .accessibilityIdentifier("submitRecall")
            }
            Button(c("Clear form and previews", "清空资料和预览", "清空資料和預覽")) {
                discardPreviews()
                clearForm()
            }.font(NuriTheme.font(14)).frame(maxWidth: .infinity, minHeight: NuriMetrics.hitSize)
                .accessibilityIdentifier("clearRecallMaterials")
        }
        .modifier(CardSurface())
        .sheet(item: $picker) { slot in
            LabRecallPicker { provider in
                picker = nil
                if let provider { load(provider, into: slot) }
            }
        }
        .onDisappear { if picker == nil { discardPreviews() } }
    }

    private func photo(_ slot: Photo, _ label: String) -> some View {
        Button { picker = slot } label: {
            HStack(spacing: 12) {
                if let image = previews[slot] {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
                } else {
                    MediaPlaceholder(cornerRadius: 12).frame(width: 64, height: 64).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(label).font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing)
                    Text(previews[slot] == nil ? c("Add photo", "添加照片", "新增照片") : c("Replace photo", "更换照片", "更換照片"))
                        .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                }
                Spacer()
                NuriIcon(name: "plus", size: 16)
            }.frame(minHeight: 72).contentShape(Rectangle())
        }.buttonStyle(StableButtonStyle()).disabled(loading != nil)
            .accessibilityIdentifier("recallPhoto-" + slot.rawValue)
    }

    private func discardPreviews() {
        requestID = nil
        loading?.cancel()
        loading = nil
        previews.removeAll()
        stoppedUsing = false
        photoError = false
    }

    private func load(_ provider: NSItemProvider, into slot: Photo) {
        let id = UUID()
        requestID = id
        photoError = false
        loading = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
            let thumbnail = data.flatMap(LabRecallPicker.thumbnail)
            DispatchQueue.main.async {
                guard requestID == id else { return }
                requestID = nil
                loading = nil
                if let thumbnail { previews[slot] = UIImage(cgImage: thumbnail) }
                else { photoError = true }
            }
        }
    }
}

private struct LabRecallPicker: UIViewControllerRepresentable {
    let selected: (NSItemProvider?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(selected) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 1
        configuration.filter = .images
        let controller = PHPickerViewController(configuration: configuration)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let selected: (NSItemProvider?) -> Void
        init(_ selected: @escaping (NSItemProvider?) -> Void) { self.selected = selected }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            selected(results.first?.itemProvider)
        }
    }

    nonisolated static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320
        ] as CFDictionary)
    }
}

private struct LabEventTimelineBounds: PreferenceKey {
    static var defaultValue: [Int: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// These are loose bundle files, not asset-catalog names. Resolve the full filename
/// so a 2x simulator also loads our 3x exports. Cache decoding across scroll updates.
private enum LabEventArtwork {
    static let timelineDot = load("u6-timeline-dot", fallback: "circle.fill")
    static let timelineRail = load("u6-timeline-rail", fallback: "line.diagonal")

    private static func load(_ name: String, fallback: String) -> UIImage {
        if let url = Bundle.main.url(forResource: name + "@3x", withExtension: "png"),
           let data = try? Data(contentsOf: url),
           let image = UIImage(data: data, scale: 3) {
            return image.withRenderingMode(.alwaysOriginal)
        }
        // Keep a visible indicator if a future build accidentally omits an asset.
        NSLog("Nuri U6: unable to decode bundled asset %@ at 3x", name)
        return UIImage(systemName: fallback) ?? UIImage()
    }
}

private struct LabEventScheduleTimeline: View {
    let steps: [LabEventInfo.Step]
    @ScaledMetric(relativeTo: .body) private var timeWidth = 48.0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .center, spacing: 12) {
                    Text(item.time).monospacedDigit().foregroundColor(LabResourceStyle.secondary)
                        .frame(width: timeWidth, alignment: .leading)
                    Text(item.title).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
                .anchorPreference(key: LabEventTimelineBounds.self, value: .bounds) { [index: $0] }
                .overlay(alignment: .leading) {
                    Image(uiImage: LabEventArtwork.timelineDot).resizable().frame(width: 12, height: 12)
                        .offset(x: -26).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.leading, 32).padding(.top, 8)
        .backgroundPreferenceValue(LabEventTimelineBounds.self) { bounds in
            GeometryReader { geometry in
                if let last = bounds[steps.count - 1] {
                    // Extend the Figma rail to the final node when Dynamic Type wraps a row.
                    Image(uiImage: LabEventArtwork.timelineRail).resizable()
                        .frame(width: 13, height: geometry[last].midY + 1)
                        .offset(x: -0.5, y: -0.5).accessibilityHidden(true)
                }
            }
        }
        .accessibilityIdentifier("u6.schedule")
    }
}

/// Both the upper ticket and the detail ticket use the same transparent side notches.
private struct LabTicketCard<Upper: View, Lower: View>: View {
    let upper: Upper
    let lower: Lower
    init(@ViewBuilder upper: () -> Upper, @ViewBuilder lower: () -> Lower) { self.upper = upper(); self.lower = lower() }
    var body: some View {
        VStack(spacing: 0) {
            upper.padding([.horizontal, .top], 20).padding(.bottom, 12).frame(maxWidth: .infinity, alignment: .leading).background(LabResourceStyle.paper)
            LabTicketTear().fill(LabResourceStyle.paper).frame(height: 32)
                .overlay {
                    GeometryReader { g in
                        Path { p in p.move(to: CGPoint(x: 28, y: 16)); p.addLine(to: CGPoint(x: g.size.width - 28, y: 16)) }
                            .stroke(NuriTheme.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [5, 6]))
                    }
                }.accessibilityHidden(true)
            lower.padding([.horizontal, .bottom], 20).padding(.top, 12).frame(maxWidth: .infinity, alignment: .leading).background(LabResourceStyle.paper)
        }.clipShape(RoundedRectangle(cornerRadius: 24)).shadow(color: NuriTheme.ink.opacity(0.06), radius: 10, y: 3)
    }
}

private struct LabTicketTear: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: .zero); p.addLine(to: CGPoint(x: rect.maxX, y: 0))
            p.addLine(to: CGPoint(x: rect.maxX - 16, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: 0, y: rect.maxY)); p.addLine(to: CGPoint(x: 16, y: rect.midY)); p.closeSubpath()
        }
    }
}

private struct LabResourceButton: View {
    @Environment(\.isEnabled) private var enabled
    let title: String
    var color: Color = NuriTheme.accent
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(NuriTheme.font(16)).lineSpacing(NuriMetrics.bodyLineSpacing).foregroundColor(.white).multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: NuriMetrics.primaryButtonHeight)
                .background(color.opacity(enabled ? 1 : 0.35), in: RoundedRectangle(cornerRadius: NuriMetrics.primaryButtonRadius))
        }.buttonStyle(StableButtonStyle())
    }
}

private struct ForYouNarrationPlayer: View {
    let initial: ForYouArticle
    let today: [ForYouItem]
    let userID: String
    let service: ForYouService
    let onClose: () -> Void

    @Environment(\.alphaVoice) private var preferredVoice
    @StateObject private var playback = ForYouNarrationPlayback()
    @State private var discovered: [ForYouItem] = []
    @State private var selectionID: String?
    @State private var advanced = false
    @State private var retry = 0

    private var language: ForYouLanguage { service.language }
    private var entries: [ForYouItem] {
        var keys = Set<String>()
        // Keep the feed order even when playback starts on the second or later item.
        let queue = today + discovered
        let ordered = queue.contains { $0.id == initial.item.id } ? queue : [initial.item] + queue
        return ordered.map { $0.id == initial.item.id ? initial.item : $0 }
            .filter { $0.canListen && keys.insert($0.id).inserted }
    }
    private var item: ForYouItem { entries.first { $0.id == selectionID } ?? initial.item }
    private var playLabel: String {
        if playback.failed { return language.copy("Try again", "重试", "重試") }
        if playback.finished { return language.copy("Replay", "重新播放", "重新播放") }
        return playback.playing ? language.copy("Pause", "暂停", "暫停") : language.copy("Play", "播放", "播放")
    }

    private var narrationLabel: String {
        switch playback.neural {
        case true?: return language.copy("Nuri narration", "Nuri 朗读", "Nuri 朗讀")
        case false?: return language.copy("On-device narration", "设备朗读", "裝置朗讀")
        case nil: return language.copy("Nuri narration", "Nuri 朗读", "Nuri 朗讀")
        }
    }

    @GestureState private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var durations: [String: Double] = [:]
    @State private var showFailure = false

    private var elapsed: Double { scrubbing ? scrubTime : playback.position }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 12) {
                    artwork(item, radius: 0)
                        .frame(height: min(geometry.size.width * 1.38, max(186, geometry.size.height - 247)))
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.65),
                                                    .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    VStack(spacing: 16) {
                        VStack(spacing: 4) {
                            ZStack {
                                ForEach(entries) { entry in
                                    playerTitle(entry).hidden().accessibilityHidden(true)
                                }
                                playerTitle(item).accessibilityAddTraits(.isHeader)
                            }.frame(maxWidth: .infinity)
                            Text(item.reference.label(language) + " · " + narrationLabel)
                                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                                .foregroundColor(NuriTheme.secondary)
                        }
                        progress
                        controls
                        playlist
                    }.padding(.horizontal, 24).padding(.bottom, 40)
                }.frame(width: geometry.size.width)
            }
            .ignoresSafeArea(.container, edges: .top)
            .background(Color(red: 244/255, green: 230/255, blue: 214/255).ignoresSafeArea()).foregroundColor(NuriTheme.ink)
            .overlay(alignment: .topTrailing) {
                Button(action: close) {
                    NuriIcon(name: "xmark", size: 20, tint: NuriTheme.ink).frame(width: 32, height: 32)
                        .background(.white.opacity(0.42), in: Circle()).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }.buttonStyle(StableButtonStyle()).padding(.trailing, 18)
                    .accessibilityLabel(language.copy("Close and return to article", "关闭听力模式，返回推文", "關閉聽力模式，返回推文"))
                    .accessibilityIdentifier("push-player-close")
            }
            .alert(language.copy("Narration unavailable", "朗读暂不可用", "朗讀暫不可用"), isPresented: $showFailure) {
                Button(language.copy("Try again", "重试", "重試")) { retry += 1 }
                Button(language.copy("Close", "关闭", "關閉"), role: .cancel, action: close)
            }
            .accessibilityAction(.escape, close)
        }
        .accessibilityIdentifier("alpha-push-player")
        .task(id: item.id + ":" + preferredVoice.rawValue + ":" + String(retry)) {
            await loadSelected()
        }
        .task {
            if today.isEmpty { discovered = await service.availableNarrationItems(userID) }
        }
        .onChange(of: playback.failed) { failed in showFailure = failed }
        .onChange(of: playback.duration) { duration in
            if duration > 0 { durations[item.id] = duration }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            if playback.playing { playback.toggle() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            if playback.playing { playback.toggle() }
        }
        .onDisappear { playback.stop() }
    }

    private func close() {
        playback.stop()
        onClose()
    }

    private func artwork(_ track: ForYouItem, radius: CGFloat) -> some View {
        PushArtwork(primary: track.image, page: track.previewPage, purpose: track.artworkPurpose)
            .clipShape(RoundedRectangle(cornerRadius: radius))
    }

    private func playerTitle(_ entry: ForYouItem) -> some View {
        Text(entry.title.replacingOccurrences(of: "\n", with: ""))
            .font(NuriTheme.font(24, bold: true)).multilineTextAlignment(.center)
            .lineLimit(2).minimumScaleFactor(0.74)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var progress: some View {
        VStack(spacing: 0) {
            GeometryReader { box in
                let width = max(1, box.size.width - 12)
                let fraction = playback.duration > 0 ? min(1, max(0, elapsed / playback.duration)) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(NuriTheme.ink.opacity(0.16)).frame(height: 3)
                    Capsule().fill(NuriTheme.title).frame(width: 6 + width * fraction, height: 3)
                    Circle().fill(NuriTheme.title).frame(width: 12, height: 12)
                        .offset(x: width * fraction)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($scrubbing) { _, active, _ in active = true }
                    .onChanged { value in
                        scrubTime = min(1, max(0, (value.location.x - 6) / width)) * playback.duration
                    }
                    .onEnded { value in
                        playback.seek(min(1, max(0, (value.location.x - 6) / width)) * playback.duration)
                    })
            }
            .frame(height: 44).padding(.vertical, -9)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(language.copy("Playback progress", "朗读进度", "朗讀進度"))
            .accessibilityValue(clockLabel(elapsed))
            .accessibilityAdjustableAction { direction in
                playback.seek(elapsed + (direction == .increment ? 15 : -15))
            }
            .accessibilityIdentifier("push-player-progress")
            .disabled(playback.duration == 0)
            HStack {
                Text(clockLabel(elapsed))
                Spacer()
                Text(clockLabel(playback.duration))
            }.font(NuriTheme.font(12)).monospacedDigit().foregroundColor(NuriTheme.secondary)
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: playback.changeSpeed) {
                Text(String(format: playback.rate.rounded() == playback.rate ? "%.1f×" : "%g×", playback.rate)).font(NuriTheme.font(16))
                    .lineSpacing(NuriMetrics.bodyLineSpacing).monospacedDigit().frame(width: 52, height: 44)
            }
            .accessibilityLabel(language.copy("Playback speed", "播放速度", "播放速度"))
            .accessibilityValue(String(format: playback.rate.rounded() == playback.rate ? "%.1f×" : "%g×", playback.rate))
            .accessibilityIdentifier("push-player-speed")
            Spacer(minLength: 0)
            Button { playback.seek(playback.position - 15) } label: {
                NuriIcon(name: "gobackward.15", size: 24).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
            }.disabled(playback.duration == 0).accessibilityLabel(language.copy("Back 15 seconds", "后退 15 秒", "倒退 15 秒"))
            Spacer(minLength: 0)
            Button(action: togglePlayback) {
                ZStack {
                    Circle().fill(NuriTheme.title)
                    if playback.loading { ProgressView().tint(.white) }
                    else {
                        NuriIcon(name: playback.failed ? "arrow.clockwise" : (playback.playing ? "pause.fill" : "play.fill"), size: 24, tint: .white)
                    }
                }.frame(width: 72, height: 72)
            }.disabled(playback.loading).accessibilityLabel(playLabel).accessibilityIdentifier("push-player-play")
            Spacer(minLength: 0)
            Button { playback.seek(playback.position + 15) } label: {
                NuriIcon(name: "goforward.15", size: 24).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
            }.disabled(playback.duration == 0).accessibilityLabel(language.copy("Forward 15 seconds", "前进 15 秒", "前進 15 秒"))
            Spacer(minLength: 0)
            Button {
                guard let first = entries.first else { return }
                if first.id == item.id { playback.restart() }
                else { changeTrack(first.id, automatic: false) }
            } label: {
                NuriIcon(name: "repeat", size: 24).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
            }.disabled(playback.duration == 0 || entries.isEmpty)
                .accessibilityLabel(language.copy("Restart playlist", "从头播放列表", "從頭播放清單"))
                .accessibilityIdentifier("push-player-repeat")
        }.buttonStyle(StableButtonStyle())
    }

    private var playlist: some View {
        VStack(spacing: 6) {
            HStack {
                Text(language.copy("Playlist", "播放列表", "播放清單")).font(NuriTheme.font(14, bold: true))
                    .lineSpacing(NuriMetrics.captionLineSpacing)
                Spacer()
                Text(language.code == "en" ? String(entries.count) : "\(entries.count) 篇").font(NuriTheme.font(12))
            }.padding(.vertical, 8)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                Button {
                    if item.id != entry.id { changeTrack(entry.id, automatic: false) }
                    else if !playback.playing && !playback.loading { togglePlayback() }
                } label: { row(entry) }
                .buttonStyle(StableButtonStyle())
                .accessibilityAddTraits(item.id == entry.id ? .isSelected : [])
                .accessibilityIdentifier("push-player-track-\(index)")
            }
        }
    }

    private func row(_ entry: ForYouItem) -> some View {
        let selected = item.id == entry.id
        let playing = language.copy("Playing", "正在播放", "正在播放")
        let status = playback.loading ? language.copy("Preparing", "准备中", "準備中") :
            playback.finished ? language.copy("Finished", "已播完", "已播完") :
            (playback.playing ? playing : language.copy("Paused", "已暂停", "已暫停"))
        return HStack(spacing: 10) {
            artwork(entry, radius: 10).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title.replacingOccurrences(of: "\n", with: "")).font(NuriTheme.font(14, bold: true))
                    .lineSpacing(NuriMetrics.captionLineSpacing).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(entry.reference.label(language))
                    HStack(spacing: 6) {
                        Image(systemName: playback.finished ? "checkmark" : (playback.playing ? "waveform" : "pause.fill")).font(.system(size: 10))
                            .frame(width: 12, height: 12)
                        ZStack(alignment: .leading) {
                            Text(playing).hidden().accessibilityHidden(true)
                            Text(language.copy("Preparing", "准备中", "準備中")).hidden().accessibilityHidden(true)
                            Text(status)
                        }
                    }.opacity(selected ? 1 : 0).accessibilityHidden(!selected)
                }.font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
            // A generated duration only exists after this item has been prepared.
            // Reserve its width without guessing a time or preparing extra audio.
            ZStack(alignment: .trailing) {
                Text("00:00").hidden().accessibilityHidden(true)
                Text(durations[entry.id].map(clockLabel) ?? "–:––")
            }.font(NuriTheme.font(12)).monospacedDigit().fixedSize()
        }
        .padding(12).frame(minHeight: 76)
        .background(selected ? NuriTheme.title.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle()).multilineTextAlignment(.leading)
    }

    private func changeTrack(_ id: String, automatic: Bool) {
        playback.stop()
        advanced = automatic
        selectionID = id
    }

    private func togglePlayback() {
        if playback.failed { retry += 1 } else { playback.toggle() }
    }

    @MainActor private func loadSelected() async {
        let target = item
        let allowBackground = advanced
        let selectedVoice = preferredVoice
        let preparation = playback.beginPreparing()
        do {
            let article: ForYouArticle?
            if target.id == initial.item.id {
                article = initial
            } else {
                article = try await service.detail(target.reference)
            }
            guard !Task.isCancelled, target.id == item.id, playback.isPreparing(preparation) else { return }
            guard let text = article?.narrationText else {
                playback.fail()
                return
            }
            let locale = article?.item.contentLanguage ?? language.code
#if NURI_PUBLIC
            let generated: URL? = nil
#else
            let generated = service.aiAllowed
                ? try? await service.narrationFile(text, locale: locale, voice: selectedVoice) : nil
#endif
            guard !Task.isCancelled, target.id == item.id, playback.isPreparing(preparation) else {
                if let generated { try? FileManager.default.removeItem(at: generated) }
                return
            }
            playback.prepare(text, language: locale == "en" ? "en-US" : locale, voice: selectedVoice, generated: generated,
                             title: target.title.replacingOccurrences(of: "\n", with: ""),
                             allowBackground: allowBackground, onEnd: {
                let list = entries
                // Never wrap. Finishing the last (or only) track leaves it selected at the end.
                guard let index = list.firstIndex(where: { $0.id == target.id }),
                      index + 1 < list.count else { return }
                changeTrack(list[index + 1].id, automatic: true)
            })
        } catch {
            guard !Task.isCancelled, target.id == item.id, playback.isPreparing(preparation) else { return }
            playback.fail()
        }
    }

    private func clockLabel(_ duration: Double) -> String {
        let seconds = duration.isFinite ? max(0, Int(duration)) : 0
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}


@MainActor
private final class ForYouNarrationPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published private(set) var playing = false
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var rate: Float = 1
    @Published private(set) var neural: Bool?

    private var player: AVAudioPlayer?
    private var job: ForYouNarrationRender?
    private var audioFile: URL?
    private var timer: Timer?
    private var audioBeforeListening: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var commands: [(MPRemoteCommand, Any, Bool)] = []
    private var previousNowPlaying: [String: Any]?
    private var previousSkipIntervals: (forward: [NSNumber], backward: [NSNumber])?
    private var didFinish: (() -> Void)?
    private var preparationID: UUID?
    var finished: Bool { duration > 0 && position >= duration && !playing }
    private let speeds: [Float] = [1, 1.25, 1.5, 2, 0.75]

    func beginPreparing() -> UUID {
        stop()
        failed = false
        loading = true
        let id = UUID()
        preparationID = id
        return id
    }

    func isPreparing(_ id: UUID) -> Bool { preparationID == id }

    func fail() {
        stop()
        failed = true
    }

    func prepare(_ content: String, language: String, voice: AlphaVoice, generated: URL?, title: String, allowBackground: Bool,
                 onEnd: @escaping () -> Void) {
        didFinish = onEnd
        if let generated {
            loading = false
            neural = true
            install(generated, title: title, allowBackground: allowBackground)
            return
        }
#if NURI_PUBLIC
        guard let utterance = try? AlphaLocalSpeech.utterance(content, locale: language, voice: voice) else {
            fail()
            return
        }
        let job = ForYouNarrationRender()
        self.job = job
        neural = false
#else
        guard let installedVoice = Self.onDeviceVoice(language, choice: voice) else {
            fail()
            return
        }
        let job = ForYouNarrationRender()
        self.job = job
        neural = false
        let utterance = AVSpeechUtterance(string: content)
        utterance.voice = installedVoice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.93
#endif
        job.synthesizer.write(utterance) { [weak self, weak job] buffer in
            guard let job, let result = job.append(buffer) else { return }
            Task { @MainActor [weak self, weak job] in
                guard let self, let job, self.job === job else {
                    if case .success(let url) = result { try? FileManager.default.removeItem(at: url) }
                    return
                }
                self.job = nil
                self.loading = false
                switch result {
                case .success(let url):
                    self.install(url, title: title, allowBackground: allowBackground)
                case .failure:
                    self.fail()
                }
            }
        }
    }

    private static func onDeviceVoice(_ language: String, choice: AlphaVoice) -> AVSpeechSynthesisVoice? {
        let preferredLanguage = Locale(identifier: language).identifier.replacingOccurrences(of: "_", with: "-")
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.caseInsensitiveCompare(preferredLanguage) == .orderedSame }
            .sorted {
                if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
                return $0.identifier < $1.identifier
            }
        let matching = voices.filter { $0.gender == choice.deviceGender }
        if choice.prefersAlternateDeviceVoice, matching.count > 1 { return matching[1] }
        return matching.first ?? voices.first ?? AVSpeechSynthesisVoice(language: preferredLanguage)
    }

    private func install(_ url: URL, title: String, allowBackground: Bool) {
        audioFile = url
        do {
            let audio = AVAudioSession.sharedInstance()
            audioBeforeListening = (audio.category, audio.mode, audio.categoryOptions)
            try audio.setCategory(.playback, mode: .spokenAudio)
            try audio.setActive(true)
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.delegate = self
            audioPlayer.enableRate = true
            audioPlayer.rate = rate
            audioPlayer.numberOfLoops = 0
            player = audioPlayer
            duration = audioPlayer.duration
            installRemoteCommands(title)
            if allowBackground || UIApplication.shared.applicationState == .active {
                if !audioPlayer.play() { fail(); return }
            }
            tick()
            if playing { startTimer() }
        } catch {
            fail()
        }
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func restart() {
        seek(0)
        setPlaying(true)
    }

    func toggle() {
        setPlaying(!playing)
    }

    private func setPlaying(_ value: Bool) {
        guard let player else { return }
        if value, !player.isPlaying {
            if position >= duration { player.currentTime = 0 }
            if !player.play() { fail(); return }
            startTimer()
        } else if !value {
            player.pause()
            stopTimer()
        }
        tick()
    }

    func seek(_ seconds: TimeInterval) {
        guard let player else { return }
        let target = min(duration, max(0, seconds))
        player.currentTime = target
        position = target
        tick()
        updateNowPlaying()
    }

    func changeSpeed() {
        let index = speeds.firstIndex(of: rate) ?? 0
        rate = speeds[(index + 1) % speeds.count]
        player?.rate = rate
        updateNowPlaying()
    }

    func stop() {
        preparationID = nil
        let old = job
        job = nil
        old?.cancel()
        stopTimer()
        player?.stop()
        player = nil
        didFinish = nil
        if let audioFile { try? FileManager.default.removeItem(at: audioFile) }
        audioFile = nil
        loading = false
        neural = nil
        playing = false
        position = 0
        duration = 0
        if !commands.isEmpty {
            for (command, token, wasEnabled) in commands {
                command.removeTarget(token)
                command.isEnabled = wasEnabled
            }
            commands.removeAll()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = previousNowPlaying
            previousNowPlaying = nil
        }
        if let previousSkipIntervals {
            let center = MPRemoteCommandCenter.shared()
            center.skipForwardCommand.preferredIntervals = previousSkipIntervals.forward
            center.skipBackwardCommand.preferredIntervals = previousSkipIntervals.backward
            self.previousSkipIntervals = nil
        }
        if let (category, mode, options) = audioBeforeListening {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, options: options)
            audioBeforeListening = nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let playerID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == playerID else { return }
            if flag {
                guard self.player?.isPlaying == false else { return }
                self.stopTimer()
                self.position = self.duration
                self.playing = false
                self.updateNowPlaying()
                self.didFinish?()
            } else {
                self.fail()
            }
        }
    }

    private func tick() {
        guard let player else { return }
        let wasPlaying = playing
        if position < duration || player.isPlaying { position = player.currentTime }
        if playing != player.isPlaying { playing = player.isPlaying }
        if wasPlaying != playing { updateNowPlaying() }
    }

    private func installRemoteCommands(_ title: String) {
        let center = MPRemoteCommandCenter.shared()
        let info = MPNowPlayingInfoCenter.default()
        previousNowPlaying = info.nowPlayingInfo
        previousSkipIntervals = (center.skipForwardCommand.preferredIntervals, center.skipBackwardCommand.preferredIntervals)
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        info.nowPlayingInfo = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: "Nuri",
                               MPMediaItemPropertyPlaybackDuration: duration]
        addCommand(center.playCommand) { [weak self] _ in self?.setPlaying(true) }
        addCommand(center.pauseCommand) { [weak self] _ in self?.setPlaying(false) }
        addCommand(center.togglePlayPauseCommand) { [weak self] _ in self?.toggle() }
        addCommand(center.skipBackwardCommand) { [weak self] _ in
            if let self { self.seek(self.position - 15) }
        }
        addCommand(center.skipForwardCommand) { [weak self] _ in
            if let self { self.seek(self.position + 15) }
        }
        addCommand(center.changePlaybackPositionCommand) { [weak self] event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { self?.seek(event.positionTime) }
        }
    }

    private func addCommand(_ command: MPRemoteCommand, action: @escaping @MainActor (MPRemoteCommandEvent) -> Void) {
        let enabled = command.isEnabled
        command.isEnabled = true
        let token = command.addTarget { event in
            Task { @MainActor in action(event) }
            return .success
        }
        commands.append((command, token, enabled))
    }

    private func updateNowPlaying() {
        guard !commands.isEmpty else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info = center.nowPlayingInfo ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? rate : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = rate
        center.nowPlayingInfo = info
    }
}

// The same on-device PCM rendering used by the current Alpha narrator.
private final class ForYouNarrationRender: @unchecked Sendable {
    private enum RenderError: Error { case noAudio }
    let synthesizer = AVSpeechSynthesizer()
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("alpha0-narration-\(UUID().uuidString).wav")
    private let lock = NSLock()
    private var writer: AVAudioFile?
    private var ended = false

    func append(_ buffer: AVAudioBuffer) -> Result<URL, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard !ended else { return nil }
        do {
            guard let pcm = buffer as? AVAudioPCMBuffer else { throw RenderError.noAudio }
            if pcm.frameLength == 0 {
                guard writer != nil else { throw RenderError.noAudio }
                writer = nil
                ended = true
                return .success(url)
            }
            if writer == nil {
                writer = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                         commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
            }
            try writer?.write(from: pcm)
            return nil
        } catch {
            ended = true
            writer = nil
            try? FileManager.default.removeItem(at: url)
            return .failure(error)
        }
    }

    @MainActor func cancel() {
        lock.lock()
        ended = true
        writer = nil
        lock.unlock()
        synthesizer.stopSpeaking(at: .immediate)
        try? FileManager.default.removeItem(at: url)
    }
}

private func readerSourceThumbnail(_ source: ForYouArticle.Source, side: CGFloat) -> some View {
    PushArtwork(primary: source.thumbnail, page: source.url, purpose: .citation)
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side <= 26 ? side / 2 : 12))
}

private func readerSheetTitle(_ language: ForYouLanguage, _ title: String, close: @escaping () -> Void) -> some View {
    HStack {
        Text(title).font(NuriTheme.font(18, bold: true)).accessibilityAddTraits(.isHeader)
        Spacer(minLength: 8)
        Button(action: close) {
            Text(language.copy("Done", "完成", "完成"))
                .font(NuriTheme.font(14)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityIdentifier("push-sheet-done")
    }
}

private struct ReaderSourcesSheet: View {
    let links: [ForYouArticle.Source]
    let reference: ForYouReference
    let service: ForYouService
    let close: () -> Void
    @Environment(\.openURL) private var openURL
    private var language: ForYouLanguage { service.language }

    var body: some View {
        VStack(spacing: 8) {
            readerSheetTitle(language, language.copy("Sources", "参考来源", "參考來源") + " · \(links.count)") {
                close()
            }
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(links, id: \.url) { link in
                        Button {
                            openURL(link.url)
                            Task { await service.record(reference, event: "external_resource_click") }
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                readerSourceThumbnail(link, side: 68)
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(link.title ?? link.url.host ?? language.copy("View source", "查看原文", "查看原文"))
                                        .font(NuriTheme.font(14)).lineSpacing(4)
                                    if let publisher = link.publisher ?? link.url.host {
                                        Text(publisher + (link.kind == "article" ? language.copy(" · Article", " · 文章", " · 文章") : "")).font(NuriTheme.font(12)).foregroundStyle(ForYouColor.quiet)
                                    }
                                }
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right").font(.system(size: 16))
                                    .foregroundStyle(ForYouColor.action)
                            }
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(StableButtonStyle())
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 12)
        .background(ForYouColor.sourcePaper.ignoresSafeArea())
        .foregroundStyle(ForYouColor.ink).tint(ForYouColor.action)
        .accessibilityIdentifier("push-source-sheet")
    }
}

// Restored branches have a server-provided origin link, not a mounted reader.
// Fetch its current sources once per branch. Never infer evidence from reply text.
struct RestoredBranchSources: Identifiable {
    let id: String
    private let links: [ForYouArticle.Source]
    private let reference: ForYouReference
    private let service: ForYouService
    var count: Int { links.count }
    var firstURL: URL? { links.first?.url }
    var firstThumbnail: URL? { links.first?.thumbnail }

    static func load(_ link: PushContentLink, token: String, locale: String) async throws -> Self? {
        guard let reference = link.reference, reference.kind != .dailyVideo, reference.kind != .localActivity,
              reference.template != "U3", reference.template != "U7" else { return nil }
        let service = ForYouService(token: token, language: ForYouLanguage(locale), aiAllowed: false)
        guard let article = try await service.detail(reference), article.sourceAvailable,
              article.isReading, article.item.reference.template != "U3", !article.links.isEmpty else { return nil }
        return Self(id: link.key, links: article.links, reference: reference, service: service)
    }

    func sheet(close: @escaping () -> Void) -> some View {
        ReaderSourcesSheet(links: links, reference: reference, service: service, close: close)
            .modifier(PushSheetSize(height: 399))
    }
}

// MARK: - Public source previews
import Foundation
import ImageIO
import UIKit
import Darwin

enum PushMediaPurpose: String, Sendable { case citation, cover, event }

/// Display-only previews. Callers supply an approved asset or the exact, available
/// public source. Never use a private API session, cookies, authentication or an
/// account-specific URL to resolve a preview. No bytes are persisted or relayed.
actor PushMediaLoader {
    static let shared = PushMediaLoader()
    private struct Request: Hashable, Sendable {
        let primary: URL?
        let page: URL?
        let purpose: PushMediaPurpose
    }
    private final class Cached: NSObject {
        let image: UIImage
        let until = ProcessInfo.processInfo.systemUptime + 900
        init(_ image: UIImage) { self.image = image }
    }
    private let images = NSCache<NSString, Cached>()
    private var pending = [Request: Task<UIImage?, Never>]()
    private var failures = [Request: TimeInterval]()

    init() {
        images.countLimit = 96
        images.totalCostLimit = 24 * 1024 * 1024
    }

    func image(primary: URL?, page: URL?, purpose: PushMediaPurpose) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let asset = PushMediaPolicy.checked(primary)
        let source = PushMediaPolicy.publicPage(page, purpose: purpose)
        guard asset != nil || source != nil else { return nil }
        let request = Request(primary: asset, page: source, purpose: purpose)
        let key = [purpose.rawValue, asset?.absoluteString ?? "", source?.absoluteString ?? ""]
            .joined(separator: "\n") as NSString
        let now = ProcessInfo.processInfo.systemUptime
        if let hit = images.object(forKey: key), hit.until > now { return hit.image }
        if let until = failures[request], until > now { return nil }
        if let task = pending[request] { return await task.value }
        let task = Task.detached(priority: .utility) { await Self.resolve(request) }
        pending[request] = task
        let result = await task.value
        pending[request] = nil
        if let image = result {
            failures[request] = nil
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            images.setObject(Cached(image), forKey: key, cost: cost)
        } else {
            if failures.count >= 128 { failures.removeAll(keepingCapacity: true) }
            failures[request] = ProcessInfo.processInfo.systemUptime + 8
        }
        return result
    }

    private static func resolve(_ request: Request) async -> UIImage? {
        let end = ProcessInfo.processInfo.systemUptime + 20
        var tried = Set<URL>()
        func preview(_ address: URL) async -> UIImage? {
            guard tried.insert(address).inserted,
                  let bytes = await PushMediaNetwork.shared.load(address, kind: .picture, end: end)
            else { return nil }
            return decode(bytes, purpose: request.purpose)
        }
        if let direct = request.primary, let image = await preview(direct) { return image }
        guard let page = request.page else { return nil }
        var pages = [page]
        let home = URL(string: "/", relativeTo: page)?.absoluteURL
        if request.purpose == .citation, let home, home != page { pages.append(home) }
        for origin in pages {
            guard let data = await PushMediaNetwork.shared.load(origin, kind: .document, end: end) else { continue }
            let options = PushMediaHTML.candidates(data, page: origin, purpose: request.purpose)
            for url in options.prefix(3) {
                if let image = await preview(url) { return image }
            }
        }
        // A site identity is suitable for the publisher only, never an event poster or cover.
        if request.purpose == .citation, let fallback = URL(string: "/favicon.ico", relativeTo: page) {
            return await preview(fallback.absoluteURL)
        }
        return nil
    }

    static func decode(_ data: Data, purpose: PushMediaPurpose) -> UIImage? {
        guard data.count <= PushMediaNetwork.Kind.picture.limit,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              ["public.jpeg", "public.png", "public.heic", "public.heif", "public.avif",
               "org.webmproject.webp", "com.compuserve.gif", "com.microsoft.ico"].contains(type),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int,
              let h = info[kCGImagePropertyPixelHeight] as? Int,
              (16...12000).contains(w), (16...12000).contains(h), w * h <= 48_000_000,
              purpose == .citation || min(w,h) >= 80 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: purpose == .citation ? 256 : 1600,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

enum PushMediaPolicy {
    static func checked(_ url: URL?) -> URL? {
        guard let url, url.absoluteString.utf8.count <= 4096,
              var c = URLComponents(url: url, resolvingAgainstBaseURL: true),
              c.scheme?.lowercased() == "https", c.user == nil, c.password == nil,
              c.port == nil || c.port == 443, let host = c.host?.lowercased(), host.count <= 253,
              c.percentEncodedHost?.lowercased() == host,
              host.range(of: #"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"#, options: .regularExpression) != nil,
              !["localhost","home","internal","local","lan","test","invalid","example","arpa","onion",
                "example.org","example.net","example.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              !c.path.contains("\\"), !c.path.contains("@"),
              !c.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              c.path.range(of: #"(?:^|/)(?:login|logout|oauth|authorize|password|reset|verify|token|userinfo|unsubscribe|redirect|track|pixel)(?:/|$)"#, options: [.regularExpression,.caseInsensitive]) == nil
        else { return nil }
        if let items = c.queryItems {
            let excluded = ["token","password","bearer","authorization","apikey","accesskey","secret",
                            "jwt","signature","credential","session","cookie","email","userid","authcode"]
            for item in items {
                let name = item.name.lowercased().filter { $0.isLetter || $0.isNumber }
                guard !["key","auth","code","sig","uid","sid","pwd","access","jwt","accessid"].contains(name),
                      !excluded.contains(where: { name.contains($0) }) else { return nil }
            }
        }
        c.fragment = nil
        return c.url
    }

    static func publicPage(_ url: URL?, purpose: PushMediaPurpose) -> URL? {
        guard let url = checked(url), let host = url.host?.lowercased(),
              var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        // Do not follow search parameters, share tokens, deep links, sign-in URLs or analytics.
        if let items = c.queryItems {
            let ids = ["id","v","p","page","eid","event_id","eventid","story_fbid","fbid","article_id"]
            let kept = items.filter { !$0.name.lowercased().hasPrefix("utm_") && !["gclid","fbclid"].contains($0.name.lowercased()) }
            guard kept.allSatisfy({ item in
                ids.contains(item.name.lowercased()) &&
                item.value?.range(of: #"^[a-zA-Z0-9_-]{1,72}$"#, options: .regularExpression) != nil
            }) else { return nil }
            if kept.count != items.count { c.queryItems = kept.isEmpty ? nil : kept }
        }
        if purpose == .event {
            // As in backend/feed/local_activities.py, detail pages only.
            if host == "www.fortbendlibraries.gov" {
                guard c.query == nil, c.path.range(of: #"^/event/[a-z0-9][a-z0-9-]{0,150}-[1-9][0-9]{0,9}/?$"#,
                         options: [.regularExpression,.caseInsensitive]) != nil else { return nil }
            } else {
                let towns = ["www.montereypark.ca.gov","www.flagstaff.az.gov","smithfieldutah.gov",
                             "www.cityoflagunaniguel.org","www.dalycity.org"]
                guard towns.contains(host),
                      (c.path.lowercased() == "/calendar.aspx" && c.queryItems?.count == 1 &&
                       c.queryItems?.first?.name.lowercased() == "eid" &&
                       c.queryItems?.first?.value?.range(of: #"^[1-9][0-9]{0,8}$"#, options: .regularExpression) != nil)
                       || (c.query == nil && c.path.lowercased().range(of: #"^/m/calendar/event/detail/[1-9][0-9]{0,8}/?$"#, options:.regularExpression) != nil)
                else { return nil }
            }
        }
        return c.url
    }

    static func linkedImage(_ raw: String, on page: URL, purpose: PushMediaPurpose) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "&amp;", with: "&")
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096, !trimmed.hasPrefix("#"),
              let linked = URL(string: trimmed, relativeTo: page)?.absoluteURL, let url = checked(linked),
              url.host?.lowercased() == page.host?.lowercased(), url != page, !url.path.isEmpty,
              !["svg","html","htm","js","php","xml","pdf"].contains(url.pathExtension.lowercased())
        else { return nil }
        if purpose != .citation {
            let path = (url.path.removingPercentEncoding ?? url.path).lowercased()
            if path.range(of: #"logo|favicon|(?:^|[/_. -])(?:brand|avatar|pixel|badge|defaultimage|placeholder|icon|sprite|banner|no[-_]?image)(?:[/_. -]|$)"#, options: .regularExpression) != nil { return nil }
        }
        return url
    }
}

/// Parse bounded head metadata only. No scripts, styles, inline content or unrelated
/// body images are loaded. Fort Bend's generic og:image is the system logo; the
/// poster belongs to its single Event object or the explicit image_src link.
enum PushMediaHTML {
    private static let tags = try! NSRegularExpression(
        pattern: #"<(link|meta|script)\b([^<>]{0,4096})>"#, options: .caseInsensitive)
    private static let attrs = try! NSRegularExpression(
        pattern: #"\s([a-zA-Z_:][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+))"#)
    private static func fields(_ source: String) -> [String: String] {
        let text = source as NSString
        var result = [String: String]()
        for m in attrs.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            let key = text.substring(with: m.range(at: 1)).lowercased()
            for i in 2...4 where m.range(at: i).location != NSNotFound {
                result[key] = text.substring(with: m.range(at: i))
            }
        }
        return result
    }

    static func candidates(_ data: Data, page: URL, purpose: PushMediaPurpose) -> [URL] {
        let raw = String(decoding: data.prefix(PushMediaNetwork.Kind.document.limit), as: UTF8.self)
        let head = String(raw[..<(raw.range(of: "</head", options: .caseInsensitive)?.lowerBound ?? raw.endIndex)])
            .replacingOccurrences(of: #"(?s)<!--.*?-->"#, with: "", options: .regularExpression)
        let text = head as NSString
        var explicit = [String](), metadata = [String](), icons = [String](), events = [[String: Any]]()
        var skipTo = 0
        for tag in tags.matches(in: head, range: NSRange(location: 0, length: text.length)).prefix(200) {
            if tag.range.location < skipTo { continue }
            let name = text.substring(with: tag.range(at: 1)).lowercased()
            let values = fields(text.substring(with: tag.range(at: 2)))
            if name == "script" {
                let start = NSMaxRange(tag.range)
                let closing = text.range(of: "</script", options: .caseInsensitive,
                                         range: NSRange(location: start, length: text.length - start))
                guard closing.location != NSNotFound else { break }
                skipTo = NSMaxRange(closing)
                guard purpose == .event, values["type"]?.lowercased() == "application/ld+json",
                      closing.location - start <= 65536 else { continue }
                let script = text.substring(with: NSRange(location: start, length: closing.location - start))
                guard let payload = try? JSONSerialization.jsonObject(with: Data(script.utf8)) else { continue }
                let object = payload as? [String:Any] ?? [:]
                let nodes = (object["@graph"] as? [[String:Any]]) ?? (payload as? [[String:Any]]) ?? [object]
                for node in nodes where node["@type"] as? String == "Event" {
                    events.append(node)
                }
            } else if name == "link", let href = values["href"] {
                let rel = (values["rel"] ?? "").lowercased().split(whereSeparator: { $0.isWhitespace })
                if rel.contains("image_src") { explicit.append(href) }
                if rel.contains("apple-touch-icon") { icons.insert(href, at: 0) }
                else if rel.contains("icon") { icons.append(href) }
            } else if name == "meta", let content = values["content"] {
                let field = (values["property"] ?? values["name"] ?? "").lowercased()
                if ["og:image","og:image:url","og:image:secure_url","twitter:image","twitter:image:src"].contains(field) {
                    metadata.append(content)
                }
            }
        }
        var posters = [String]()
        if purpose == .event {
            guard events.count <= 1 else { return [] }
            if let event = events.first {
                if let status = event["eventStatus"] as? String, !status.hasSuffix("/EventScheduled") { return [] }
                if let address = event["url"] as? String,
                   URL(string: address, relativeTo: page)?.absoluteURL != page { return [] }
                let rawImages: [Any] = event["image"] as? [Any] ?? [event["image"] ?? ""]
                for item in rawImages.prefix(4) {
                    let fields = item as? [String:Any]
                    if let url = (item as? String) ?? (fields?["url"] as? String) ?? (fields?["contentUrl"] as? String) {
                        posters.append(url)
                    }
                }
            }
        }
        let choices = posters + explicit + metadata + (purpose == .citation ? icons : [])
        var seen = Set<URL>()
        return choices.compactMap { item in
            guard let url = PushMediaPolicy.linkedImage(item, on: page, purpose: purpose),
                  seen.insert(url).inserted else { return nil }
            return url
        }
    }
}

private actor PushMediaNetwork {
    enum Kind: Sendable {
        case picture, document
        var limit: Int { self == .picture ? 6 * 1024 * 1024 : 384 * 1024 }
        var accept: String { self == .picture ? "image/*" : "text/html,application/xhtml+xml" }
        func allows(_ mime: String?) -> Bool {
            let types = self == .picture
                ? ["image/jpeg","image/png","image/webp","image/gif","image/heic","image/avif",
                   "image/heif","image/x-icon","image/vnd.microsoft.icon","image/ico","image/jpg"]
                : ["text/html","application/xhtml+xml"]
            return types.contains(mime?.lowercased() ?? "")
        }
    }
    static let shared = PushMediaNetwork()
    private struct Key: Hashable {
        let url: URL
        let kind: Kind
    }
    private var loading = [Key: Task<Data?, Never>]()
    private var active = 0
    private var waiting: [CheckedContinuation<Void,Never>] = []

    func load(_ url: URL, kind: Kind, end: TimeInterval) async -> Data? {
        guard let checked = PushMediaPolicy.checked(url), end > ProcessInfo.processInfo.systemUptime else { return nil }
        let key = Key(url: checked, kind: kind)
        if let task = loading[key] { return await task.value }
        guard loading.count < 64 else { return nil }
        let task = Task { await fetch(checked, kind: kind, end: end) }
        loading[key] = task
        let bytes = await task.value
        loading[key] = nil
        return bytes
    }

    private func fetch(_ url: URL, kind: Kind, end: TimeInterval) async -> Data? {
        if active >= 4 {
            await withCheckedContinuation { waiting.append($0) }
        } else { active += 1 }
        defer {
            if waiting.isEmpty { active -= 1 } else { waiting.removeFirst().resume() }
        }
        guard end > ProcessInfo.processInfo.systemUptime, let host = url.host,
              await PushMediaDNS.allowed(host) else { return nil }
        for pass in 0...1 {
            let remaining = min(5, end - ProcessInfo.processInfo.systemUptime)
            guard remaining > 0.15 else { return nil }
            let response = await PushMediaDownload.get(url, kind: kind, timeout: remaining)
            if response.data != nil || !response.retry || pass != 0 { return response.data }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return nil
    }
}

private final class PushMediaDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Result: Sendable {
        let data: Data?
        let retry: Bool
    }
    private let kind: PushMediaNetwork.Kind
    private let completion: CheckedContinuation<Result, Never>
    private var received = Data()
    private var accepted = false
    private var rejected = false

    private init(kind: PushMediaNetwork.Kind, completion: CheckedContinuation<Result, Never>) {
        self.kind = kind
        self.completion = completion
    }

    static func get(_ url: URL, kind: PushMediaNetwork.Kind, timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { callback in
            let settings = URLSessionConfiguration.ephemeral
            settings.httpCookieStorage = nil
            settings.httpShouldSetCookies = false
            settings.httpCookieAcceptPolicy = .never
            settings.urlCache = nil
            settings.urlCredentialStorage = nil
            settings.requestCachePolicy = .reloadIgnoringLocalCacheData
            settings.timeoutIntervalForRequest = timeout
            settings.timeoutIntervalForResource = timeout
            let bridge = PushMediaDownload(kind: kind, completion: callback)
            let session = URLSession(configuration: settings, delegate: bridge, delegateQueue: nil)
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.setValue(kind.accept, forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            session.dataTask(with: request).resume()
            session.finishTasksAndInvalidate()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(trust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        accepted = (response as? HTTPURLResponse)?.statusCode == 200 && kind.allows(response.mimeType)
            && (kind == .document || response.expectedContentLength <= Int64(kind.limit))
        rejected = !accepted
        completionHandler(accepted ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard accepted, !rejected else { return }
        let count = kind.limit - received.count
        if kind == .document {
            let start = max(0, received.count - 7)
            received.append(data.prefix(count))
            if received.count == kind.limit || received.range(of: Data("</head>".utf8), in: start..<received.count) != nil {
                dataTask.cancel()
            }
        } else if data.count <= count {
            received.append(data)
        } else {
            rejected = true
            dataTask.cancel()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let code = (error as? URLError)?.code
        let valid = accepted && !rejected && !received.isEmpty && (error == nil || (kind == .document && code == .cancelled))
        let retry = code == .networkConnectionLost || code == .cannotConnectToHost || code == .timedOut
        completion.resume(returning: Result(data: valid ? received : nil, retry: !rejected && retry))
    }
}

/// Fail closed for hostnames resolving to any local, private, link-local, multicast
/// or reserved destination. Resolver work is off the cooperative actor pool.
enum PushMediaDNS {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var result: CheckedContinuation<Bool, Never>?
        init(_ result: CheckedContinuation<Bool, Never>) { self.result = result }
        func complete(_ allowed: Bool) {
            lock.lock()
            let receiver = result
            result = nil
            lock.unlock()
            receiver?.resume(returning: allowed)
        }
    }
    static func allowed(_ host: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let gate = Gate(continuation)
            let queue = DispatchQueue.global(qos: .utility)
            // Cold iOS resolvers can exceed 2.5 s. Keep the same address
            // checks and bound this lookup within the overall request deadline.
            queue.asyncAfter(deadline: .now() + 6) { gate.complete(false) }
            queue.async { gate.complete(check(host)) }
        }
    }
    private static func check(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let addresses = result else { return false }
        defer { freeaddrinfo(addresses) }
        while let node = result {
            defer { result = node.pointee.ai_next }
            guard let raw = node.pointee.ai_addr else { return false }
            switch node.pointee.ai_family {
            case AF_INET:
                let ip = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                guard publicIPv4(UInt32(bigEndian: ip)) else { return false }
            case AF_INET6:
                var ip = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: &ip) { Array($0) }
                if bytes.prefix(12).elementsEqual([0,100,255,155,0,0,0,0,0,0,0,0]) {
                    guard publicIPv4(bytes.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }) else { return false }
                } else {
                    guard (0x20...0x3f).contains(bytes[0]), !bytes.starts(with: [0x20,0x01,0x0d,0xb8]),
                          !bytes.starts(with: [0x20,0x02]) else { return false }
                }
            default: return false
            }
        }
        return true
    }
    static func publicIPv4(_ ip: UInt32) -> Bool {
        let a = ip >> 24, b = (ip >> 16) & 255, c = (ip >> 8) & 255
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        if a == 169 && b == 254 || a == 172 && (16...31).contains(b) { return false }
        if a == 192 && (b == 168 || b == 0 || (b == 88 && c == 99)) { return false }
        if a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)) { return false }
        return !(a == 203 && b == 0 && c == 113)
    }
}

struct PushArtwork: View {
    let primary: URL?
    let page: URL?
    let purpose: PushMediaPurpose
    var fit = false
    var onImage: ((UIImage?) -> Void)?
    var podcastName: String? = nil
    var podcastHost: String? = nil
    @State private var content: UIImage?
    @State private var displayed: [String]?
    @Environment(\.scenePhase) private var phase
    @State private var retry = 0

    private var identity: [String] { [primary?.absoluteString ?? "", page?.absoluteString ?? "", purpose.rawValue] }

    var body: some View {
        let id = identity
        let current = displayed == id ? content : nil
        return GeometryReader { geometry in
            ZStack {
                if let current {
                    Image(uiImage: current).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else if purpose == .citation {
                    Color(red: 0.96, green: 0.93, blue: 0.94)
                        .overlay { Image(systemName: "link").resizable().scaledToFit()
                            .foregroundColor(NuriTheme.accent).padding(geometry.size.width * 0.24) }
                } else if let name = podcastName {
                    Color(red: 118/255, green: 60/255, blue: 83/255)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(name.count == 4 && name.unicodeScalars.allSatisfy({ $0.properties.isIdeographic })
                             ? String(name.prefix(2)) + "\n" + String(name.suffix(2)) : name)
                            .font(NuriTheme.font(26, bold: true, serif: true))
                            .lineLimit(2).minimumScaleFactor(0.57)
                        if let host = podcastHost {
                            Text(host).font(NuriTheme.font(9)).lineLimit(2)
                        }
                    }
                    .foregroundColor(Color(red: 1, green: 0.95, blue: 0.9))
                    .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    Image("AlphaPushPlaceholder").resizable().scaledToFill()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier(current == nil ? "push-artwork-fallback" : "push-artwork-loaded")
        .accessibilityLabel(page?.host ?? primary?.host ?? "Nuri")
        .task(id: id + [String(retry)]) {
            if displayed == id && content != nil { return }
            displayed = nil
            content = nil
            onImage?(nil)
            guard primary != nil || page != nil else { return }
            var loaded = await PushMediaLoader.shared.image(primary: primary, page: page, purpose: purpose)
            if loaded == nil {
                // A cold connection or a queue of thumbnails can exhaust the first
                // deadline. Retry once after the shared negative cache expires.
                do { try await Task.sleep(nanoseconds: 8_250_000_000) } catch { return }
                guard !Task.isCancelled, phase == .active, identity == id else { return }
                loaded = await PushMediaLoader.shared.image(primary: primary, page: page, purpose: purpose)
            }
            guard !Task.isCancelled, identity == id else { return }
            displayed = id
            content = loaded
            onImage?(loaded)
        }
        .onChange(of: phase) { if $0 == .active && content == nil { retry += 1 } }
    }
}
