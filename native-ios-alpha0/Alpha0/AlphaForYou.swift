import AVFoundation
import CoreText
import MediaPlayer
import SwiftUI
import UIKit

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
    let onUnauthorized: () -> Void

    var body: some View {
        let reference = ForYouReference(kind: isVideo ? .dailyVideo : .dailyPost, itemID: itemID)
        let item = ForYouItem(reference: reference, title: title)
        return ForYouDetail(
            userID: userID,
            item: item,
            service: ForYouService(token: token, language: ForYouLanguage(localeCode), aiAllowed: aiAllowed),
            onUnauthorized: onUnauthorized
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
    let onUnauthorized: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        if let ref = link.reference {
            ForYouDetail(userID: userID, item: ForYouItem(reference: ref, title: ""),
                         service: ForYouService(token: token, language: ForYouLanguage(locale), aiAllowed: aiAllowed),
                         readOnly: true, onUnauthorized: onUnauthorized)
        } else {
            Button(ForYouLanguage(locale).copy("Unavailable · Close", "内容不可用 · 关闭", "內容不可用 · 關閉")) { dismiss() }
        }
    }
}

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
    @State private var loadID: UUID?

    private var language: ForYouLanguage { service.language }
    private var dateLabel: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.code == "en" ? "en-US" : language.code)
        formatter.dateFormat = language.code == "en" ? "EEEE, MMMM d" : "M月d日 EEEE"
        return formatter.string(from: .now)
    }
    private var visibleToday: [ForYouItem] {
        today.filter { !history.isHidden($0.id) }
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
        .task(id: service.token) { await refresh() }
        .onAppear { history = ForYouHistory.read(userID: userID) }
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
                        NavigationLink(destination: detail(item)) {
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
        return VStack(alignment: .leading, spacing: 0) {
            NavigationLink(destination: detail(item)) {
                VStack(alignment: .leading, spacing: 0) {
                    if item.image != nil || isFirst {
                        ForYouCover(url: item.image)
                            .frame(height: isFirst ? 184 : 122)
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .padding(.bottom, 12)
                    }
                    ForYouFont.text(item.reference.label(language), size: 12, lineHeight: 20)
                        .foregroundStyle(ForYouColor.quiet)
                    ForYouFont.text(item.title, size: 24, lineHeight: 32, weight: .bold, serif: isFirst)
                        .padding(.bottom, 3)
                    if let summary = item.summary {
                        ForYouFont.text(summary, size: 14, lineHeight: 22, limit: 2)
                            .foregroundStyle(ForYouColor.quiet)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.title)
            .accessibilityIdentifier("push-today-item-\(index)")
            if item.canListen {
                NavigationLink(destination: detail(item, listen: true)) {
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
            ForYouCover(url: item.image)
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                Text(item.reference.label(language)).font(.system(size: 12)).foregroundColor(ForYouColor.quiet)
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
        ForYouDetail(
            userID: userID,
            item: item,
            service: service,
            openListening: listen,
            today: visibleToday,
            onHistoryChanged: { history = ForYouHistory.read(userID: userID) },
            onUnauthorized: onUnauthorized
        )
    }

    @MainActor private func refresh() async {
        let generation = UUID()
        loadID = generation
        loading = true
        failed = false
        pending = false
        history = ForYouHistory.read(userID: userID)
        let kinds: [ForYouKind] = service.aiAllowed ? ForYouKind.allCases : [.localActivity]
        await withTaskGroup(of: ForYouRefresh.self) { group in
            for kind in kinds {
                group.addTask { await service.fetch(kind) }
            }
            group.addTask { await service.delivered() }
            group.addTask {
                do { return .feedback(try await PushFeedbackClient(token: service.token).all()) }
                catch AlphaAPIError.unauthorized { return .unauthorized }
                catch { return .feedback([]) } // Keep the user cache offline or against a legacy API.
            }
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
    @State private var canJump = false
    @State private var jumpVisible = false
    @State private var editorFocused = false
    @State private var galleryIndex = 0
    @State private var lastMotion: TimeInterval = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showGallery = false
    @State private var gallery: [URL] = []
    @State private var showingFeedback = false
    @State private var showingPlayer = false
    @State private var recordedOpen = false
    @State private var attempt = 0

    private var language: ForYouLanguage { service.language }


    var body: some View {
        VStack(spacing: 0) {
            if let article {
                if service.aiAllowed && !readOnly && article.sourceAvailable {
                    AlphaChat(userID: userID, token: service.token,
                              push: PushChatEntry(id: item.id, content: article.item.reference.link(language.code),
                                                  reader: AnyView(reader(article)), onEditorFocus: { focused in
                                                    editorFocused = focused
                                                    if focused { jumpVisible = false }
                                                  }),
                              onUnauthorized: onUnauthorized, aiAllowed: service.aiAllowed)
                        .environment(\.locale, Locale(identifier: language.code))
                } else { reader(article) }
            } else if loading {
                readerBack
                ProgressView().tint(ForYouColor.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    readerBack
                    Text(error ?? language.copy("This recommendation is unavailable.", "这条推荐暂时不可用。", "這則推薦暫時無法使用。"))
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
                    Button(language.copy("Try again", "重试", "重試")) { attempt += 1 }
                        .foregroundStyle(ForYouColor.accent)
                        .disabled(syncing)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(ForYouColor.ink)
        .background { ForYouBackdrop() }
        .navigationBarHidden(true)
        .accessibilityIdentifier("alpha-push-reader")
        .task(id: attempt) { await load() }
        .sheet(item: $activeSources) { selection in
            sourceSheet(selection.links)
                .modifier(PushSheetSize(height: 399))
        }
        .sheet(isPresented: $showingFeedback) {
            reasonSheet.modifier(PushSheetSize(height: 220))
        }
        .fullScreenCover(isPresented: $showGallery) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                TabView(selection: $galleryIndex) {
                    ForEach(Array(gallery.enumerated()), id: \.offset) { index, url in
                        AsyncImage(url: url) { phase in
                            if let image = phase.image { image.resizable().scaledToFit() }
                            else if phase.error != nil { Image(systemName: "photo").foregroundStyle(.white) }
                            else { ProgressView().tint(.white) }
                        }.tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .accessibilityIdentifier("push-gallery")
                .overlay(alignment: .bottom) {
                    if gallery.count > 1 {
                        HStack(spacing: 24) {
                            Button { withAnimation { galleryIndex -= 1 } } label: {
                                Image(systemName: "chevron.left").frame(width: 44, height: 44)
                            }
                            .disabled(galleryIndex == 0)
                            .accessibilityLabel(language.copy("Previous", "上一张", "上一張"))
                            Text("\(galleryIndex + 1) / \(gallery.count)").monospacedDigit()
                            Button { withAnimation { galleryIndex += 1 } } label: {
                                Image(systemName: "chevron.right").frame(width: 44, height: 44)
                            }
                            .disabled(galleryIndex >= gallery.count - 1)
                            .accessibilityLabel(language.copy("Next", "下一张", "下一張"))
                        }
                        .foregroundStyle(.white)
                        .background(.black.opacity(0.5), in: Capsule()).padding(.bottom, 12)
                    }
                }
                Button { showGallery = false } label: {
                    Image(systemName: "xmark.circle.fill").font(.title).foregroundStyle(.white).frame(width: 52, height: 52)
                }.accessibilityLabel(language.copy("Close", "关闭", "關閉"))
            }
        }
        .fullScreenCover(isPresented: $showingPlayer) {
            if let article, article.item.canListen {
                ForYouNarrationPlayer(initial: article, today: today, userID: userID, service: service) {
                    showingPlayer = false
                }
            }
        }
    }

    private var readerBack: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 18))
                    .foregroundStyle(ForYouColor.action)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("push-reader-back")
            .accessibilityLabel(language.copy("Back", "返回", "返回"))
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private func reader(_ article: ForYouArticle) -> some View {
        GeometryReader { bounds in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        Color.clear.frame(height: 48).id("reader-top")
                        if article.isReading { readerHeading(article) }
                        story(article)
                        feedbackActions(article)
                        Color.clear.frame(height: 56).id("reader-bottom")
                    }
                    .padding(.horizontal, 12)
                    .background(PushScrollMotion { position, userScrolled in
                        if atEnd != position.atEnd { atEnd = position.atEnd }
                        if canJump != position.canJump { canJump = position.canJump }
                        if !position.canJump { jumpVisible = false }
                        else if userScrolled { markScrollActivity() }
                    })
                }
                .frame(width: bounds.size.width, height: bounds.size.height)
                .accessibilityIdentifier("push-article-scroll")
                .overlay(alignment: .topLeading) { readerBack }
                .overlay(alignment: .bottomTrailing) {
                    if jumpVisible && canJump && !editorFocused {
                        Button {
                            markScrollActivity()
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                proxy.scrollTo(atEnd ? "reader-top" : "reader-bottom", anchor: atEnd ? .top : .bottom)
                            }
                        } label: {
                            Image(systemName: atEnd ? "arrow.up" : "arrow.down")
                                .font(.system(size: 16)).foregroundStyle(ForYouColor.action)
                                .frame(width: 32, height: 32).background(.ultraThinMaterial, in: Circle())
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("push-reader-jump")
                        .accessibilityLabel(atEnd ? language.copy("Back to top", "回到文章顶部", "回到文章頂部")
                                                : language.copy("Jump to end", "滑到文章底部", "滑到文章底部"))
                        .padding(.trailing, 24)
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: jumpVisible)
                .task(id: jumpVisible) {
                    guard jumpVisible else { return }
                    while !Task.isCancelled {
                        let remaining = lastMotion + 2 - ProcessInfo.processInfo.systemUptime
                        if remaining <= 0 { jumpVisible = false; return }
                        do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
                        catch { return }
                    }
                }
            }
        }
        .background { ForYouBackdrop() }
    }

    private func markScrollActivity() {
        guard !editorFocused else { return }
        lastMotion = ProcessInfo.processInfo.systemUptime
        jumpVisible = true
    }

    private func readerHeading(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if article.item.published != nil || article.item.canListen {
                HStack(spacing: 8) {
                    if let published = article.item.published {
                        let locale = Locale(identifier: language.code == "en" ? "en-US" : language.code)
                        Text(published.formatted(Date.FormatStyle(date: .long, time: .shortened, locale: locale)))
                            .font(.system(size: 12)).foregroundStyle(ForYouColor.ink)
                    }
                    Spacer(minLength: 0)
                    if article.item.canListen {
                        Button { showingPlayer = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "headphones").font(.system(size: 16)).foregroundStyle(ForYouColor.action)
                                Text(language.copy("Listen", "听全文", "聽全文")).font(.system(size: 12))
                            }
                            .padding(.horizontal, 12).frame(minHeight: 32)
                            .background(.white.opacity(0.55), in: Capsule())
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("push-article-listen")
                    }
                }
            }
            ForYouFont.text(article.item.title, size: 32, lineHeight: 42, weight: .bold, serif: true)
                .foregroundStyle(ForYouColor.plum)
                .accessibilityAddTraits(.isHeader)
            Text(article.item.reference.label(language)).font(.system(size: 12)).foregroundStyle(ForYouColor.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.bottom, 12)
    }

    private func story(_ article: ForYouArticle) -> some View {
        let sections = article.sections
        let media = article.item.reference.template == "U3" || article.item.reference.kind == .dailyVideo
        let longForm = article.item.reference.kind == .personalized && (article.item.reference.template ?? "U2") == "U2"
        return VStack(alignment: .leading, spacing: 15) {
            if !article.isReading {
                Text(article.item.title)
                    .font(ForYouFont.serif(28))
                    .foregroundStyle(ForYouColor.plum)
                    .accessibilityAddTraits(.isHeader)
            }
            if !article.sourceAvailable {
                Text(language.copy("Source unavailable. New feedback and questions are paused.",
                                   "来源暂不可用，暂时无法新增反馈或提问。",
                                   "來源暫時無法使用，暫時無法新增回饋或提問。"))
                    .font(.footnote).foregroundStyle(ForYouColor.quiet)
            }
            if article.isReading && !media && !article.links.isEmpty { sourceSummary(article.links) }
            if let cover = article.item.image { galleryButton([cover], title: article.item.title) }
            if media, let original = article.links.first {
                Button {
                    openURL(original.url)
                    Task { await service.record(item.reference, event: "external_resource_click") }
                } label: {
                    Label(article.item.reference.kind == .dailyVideo
                          ? language.copy("Watch original", "观看原视频", "觀看原影片")
                          : language.copy("Original podcast", "听原播客", "聽原播客"), systemImage: "play.circle")
                }.foregroundStyle(ForYouColor.accent)
                if let title = original.title, title != article.item.title { Text(title).font(.headline) }
                if let source = article.item.source, source != original.title { Text(source).font(.footnote) }
                Text(language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀")).font(.headline)
            }
            if let summary = article.item.summary {
                Text(summary).font(.system(size: 16)).lineSpacing(5)
            }
            ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                VStack(alignment: .leading, spacing: 6) {
                    if let title = section.title {
                        if longForm {
                            Button {
                                if collapsed.contains(index) { collapsed.remove(index) } else { collapsed.insert(index) }
                            } label: {
                                HStack {
                                    Text(title).font(.system(size: 20, weight: .bold)).multilineTextAlignment(.leading)
                                    Spacer()
                                    Image(systemName: collapsed.contains(index) ? "plus" : "minus")
                                        .font(.system(size: 20)).foregroundStyle(ForYouColor.action)
                                        .frame(width: 32, height: 32).background(.white.opacity(0.6), in: Circle())
                                }.frame(minHeight: 48).contentShape(Rectangle()).transaction { $0.animation = nil }
                            }
                            .buttonStyle(PushStableButtonStyle())
                            .accessibilityIdentifier("push-chapter-\(index)")
                            .accessibilityValue(collapsed.contains(index)
                                ? language.copy("Collapsed", "已收拢", "已收攏")
                                : language.copy("Expanded", "已展开", "已展開"))
                        } else { Text(title).font(.headline) }
                    }
                    if !collapsed.contains(index) {
                        Text(section.body).font(.system(size: 16)).lineSpacing(5)
                        if !section.images.isEmpty { galleryButton(section.images, title: section.title ?? article.item.title) }
                        if !media && !section.links.isEmpty { sourcePill(section.links, index: index) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if let venue = article.venue {
                PushMapCard(venue: venue, language: language.code).id(venue.id)
            }
            if !article.isReading && !article.links.isEmpty { sourceSummary(article.links, curated: false) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background { ForYouSurface(radius: 28) }
    }

    private func feedbackActions(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                actionIcon("doc.on.doc", label: language.copy("Copy", "复制", "複製")) {
                    UIPasteboard.general.string = article.bodyText
                }
                .accessibilityIdentifier("push-article-copy")
                actionIcon(hidden ? "hand.thumbsdown.fill" : "hand.thumbsdown", label: hidden
                           ? language.copy("Undo dislike", "取消不喜欢", "取消不喜歡")
                           : language.copy("Dislike", "不喜欢", "不喜歡")) {
                    let undo = hidden
                    update(undo ? "undo_dislike" : "dislike")
                    showingFeedback = !undo
                }
                .disabled(syncing || retryRequest != nil || (!article.sourceAvailable && !hidden))
                .accessibilityAddTraits(hidden ? [.isSelected] : [])
                .accessibilityIdentifier("push-article-dislike")
                Spacer()
                if syncing { ProgressView() }
                actionIcon(saved ? "bookmark.fill" : "bookmark", label: saved
                           ? language.copy("Remove from Saved", "取消收藏", "取消收藏") : language.saved) {
                    update(saved ? "unsave" : "save")
                }
                .disabled(syncing || retryRequest != nil || (!article.sourceAvailable && !saved))
                .accessibilityAddTraits(saved ? [.isSelected] : [])
                .accessibilityIdentifier("push-article-save")
            }
            .frame(height: 56, alignment: .top)
            feedbackStatus
        }
    }

    private var reasonSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            sheetTitle(language.copy("See fewer like this", "减少这类推荐", "減少這類推薦")) {
                showingFeedback = false
            }
            Text(language.copy("Reasons are optional", "原因选填", "原因選填"))
                .font(.system(size: 14)).foregroundStyle(ForYouColor.quiet)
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
            Text(label).font(.system(size: 14)).fixedSize()
                .padding(.horizontal, 10).frame(minHeight: 44)
                .background(reasons.contains(code) ? ForYouColor.action.opacity(0.14) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(reasons.contains(code) ? [.isSelected] : [])
        .accessibilityIdentifier("push-reason-" + code)
        .disabled(!hidden || syncing || retryRequest != nil)
    }

    private func galleryButton(_ images: [URL], title: String) -> some View {
        Button {
            galleryIndex = 0
            gallery = images
            showGallery = true
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ForEach(Array(images.prefix(3).enumerated().reversed()), id: \.offset) { i, url in
                    ForYouCover(url: url).frame(height: 184).clipShape(RoundedRectangle(cornerRadius: 22))
                        .offset(x: CGFloat(i * 4), y: CGFloat(i * -4))
                }
                if images.count > 1 { Text("\(images.count)").padding(8).background(.thinMaterial, in: Circle()).padding(8) }
            }
        }.buttonStyle(.plain).accessibilityLabel(title)
    }

    private func sourceSummary(_ links: [ForYouArticle.Source], curated: Bool = true) -> some View {
        let count = links.count
        let label = curated
            ? language.copy("Curated by Nuri · \(count) " + (count == 1 ? "source" : "sources"),
                            "Nuri 整理 · 参考 \(count) 篇内容", "Nuri 整理 · 參考 \(count) 篇內容")
            : language.copy("Sources", "参考来源", "參考來源") + " · \(count)"
        return Button {
            activeSources = SourceSelection(links: links)
        } label: {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 12)).foregroundStyle(ForYouColor.quiet)
                Image(systemName: "chevron.right").font(.system(size: 16)).foregroundStyle(ForYouColor.action)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("push-article-source-entry")
    }

    private func sourcePill(_ links: [ForYouArticle.Source], index: Int) -> some View {
        Button {
            activeSources = SourceSelection(links: links)
        } label: {
            HStack(spacing: 6) {
                if let first = links.first { sourceThumbnail(first, side: 20) }
                if links.count > 1 {
                    Text("+\(links.count - 1)").font(.system(size: 12)).foregroundStyle(ForYouColor.quiet)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(ForYouColor.sourcePaper, in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(language.copy("View sources for this section · \(links.count)",
                                         "查看此段 \(links.count) 篇参考来源", "查看此段 \(links.count) 篇參考來源"))
        .accessibilityIdentifier("push-citation-\(index)")
    }

    private func sourceThumbnail(_ source: ForYouArticle.Source, side: CGFloat) -> some View {
        let fallback = Text(String((source.publisher ?? source.title ?? source.url.host ?? "↗").prefix(1)))
            .font(.system(size: side < 30 ? 12 : 22, weight: .medium))
            .foregroundStyle(ForYouColor.action)
        return ZStack {
            ForYouColor.action.opacity(0.12)
            if let thumbnail = source.thumbnail {
                AsyncImage(url: thumbnail) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                    else { fallback }
                }
            } else { fallback }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: min(12, side / 2)))
        .accessibilityHidden(true)
    }

    private func actionIcon(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .regular)).symbolRenderingMode(.monochrome)
                .foregroundStyle(ForYouColor.action)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func sheetTitle(_ title: String, close: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 18, weight: .bold)).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button(language.copy("Done", "完成", "完成"), action: close)
                .font(.system(size: 14)).frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("push-sheet-done")
        }
    }

    private func sourceSheet(_ links: [ForYouArticle.Source]) -> some View {
        VStack(spacing: 8) {
            sheetTitle(language.copy("Sources", "参考来源", "參考來源") + " · \(links.count)") {
                activeSources = nil
            }
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(links, id: \.url) { link in
                        Button {
                            openURL(link.url)
                            Task { await service.record(item.reference, event: "external_resource_click") }
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                sourceThumbnail(link, side: 68)
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(link.title ?? link.url.host ?? language.copy("View source", "查看原文", "查看原文"))
                                        .font(.system(size: 14)).lineSpacing(4)
                                    if let publisher = link.publisher ?? link.url.host {
                                        Text(publisher).font(.system(size: 12)).foregroundStyle(ForYouColor.quiet)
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
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 12)
        .background(ForYouColor.sourcePaper.ignoresSafeArea())
        .foregroundStyle(ForYouColor.ink).tint(ForYouColor.action)
        .accessibilityIdentifier("push-source-sheet")
    }

    @MainActor private func reflect(_ history: ForYouHistory) {
        saved = history.saved.contains { $0.id == item.id }
        hidden = history.disliked?.contains(item.id) == true || history.isHidden(item.id)
        if !hidden { showingFeedback = false }
        reasons = history.reasonSets?[item.id] ?? []
        onHistoryChanged()
    }

    @MainActor private func reloadFeedback() async {
        do {
            let records = try await PushFeedbackClient(token: service.token).all()
            guard !Task.isCancelled else { return }
            var history = ForYouHistory.read(userID: userID)
            for record in records.reversed() { history.apply(record, known: article?.item ?? item) }
            history.persist(userID: userID)
            if !syncing { reflect(history); syncError = false; retryRequest = nil }
        } catch AlphaAPIError.unauthorized { onUnauthorized() }
        catch { if !Task.isCancelled { syncError = true } }
    }

    @MainActor private func update(_ action: String, _ selected: Set<String>? = nil) {
        let link = item.reference.link(language.code)
        let rev = ForYouHistory.read(userID: userID).revisions?[link.key] ?? 0
        submit(PushFeedbackRequest(link: link, action: action, revision: rev, reasons: selected))
    }

    @MainActor private func submit(_ request: PushFeedbackRequest) {
        guard !syncing, article?.sourceAvailable == true ||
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
            self.error = language.copy("This content couldn’t load.", "暂时无法加载内容。", "暫時無法載入內容。")
        }
        guard !Task.isCancelled else { return }
        loading = false
        await reloadFeedback()
    }
}

private struct PushStableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

// SwiftUI preference frames can transiently be .zero. Use the same scroll range
// as UIScrollView and ignore unmeasured layouts instead of treating them as the end.
private struct PushReaderPosition: Equatable {
    let canJump: Bool
    let atEnd: Bool

    init?(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat,
          topInset: CGFloat, bottomInset: CGFloat) {
        guard contentHeight > 0, viewportHeight > 0 else { return nil }
        let tolerance: CGFloat = 24
        let start = -topInset
        let end = max(start, contentHeight - viewportHeight + bottomInset)
        canJump = end - start > tolerance
        atEnd = canJump && offset >= end - tolerance
    }
}

// All movements update the arrow, including animated jumps. Only user motion
// should show it or restart its idle timer. Keep SwiftUI's scroll delegate intact.
private struct PushScrollMotion: UIViewRepresentable {
    let changed: (PushReaderPosition, Bool) -> Void
    final class Probe: UIView {
        var changed: ((PushReaderPosition, Bool) -> Void)?
        private weak var owner: UIScrollView?
        private var observations = [NSKeyValueObservation]()
        private var scheduled = false
        private var userScrolled = false
        private var lastPosition: PushReaderPosition?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        private func attach() {
            var ancestor = superview
            while let node = ancestor, !(node is UIScrollView) { ancestor = node.superview }
            guard window != nil, let scroll = ancestor as? UIScrollView else { detach(); return }
            if owner !== scroll {
                detach()
                owner = scroll
                observations = [
                    scroll.observe(\.contentOffset, options: [.old, .new]) { [weak self] view, change in
                        guard change.oldValue?.y != change.newValue?.y else { return }
                        self?.schedule(user: view.isTracking || view.isDragging || view.isDecelerating)
                    },
                    scroll.observe(\.contentSize) { [weak self] _, _ in self?.schedule() },
                    scroll.observe(\.bounds, options: [.old, .new]) { [weak self] _, change in
                        if change.oldValue?.size != change.newValue?.size { self?.schedule() }
                    },
                    scroll.observe(\.adjustedContentInset) { [weak self] _, _ in self?.schedule() }
                ]
            }
            schedule()
        }

        // Coalesce the size, inset and offset changes from each layout pass.
        private func schedule(user: Bool = false) {
            userScrolled = userScrolled || user
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        private func report() {
            scheduled = false
            let active = userScrolled
            userScrolled = false
            guard let scroll = owner, scroll.window != nil,
                  let position = PushReaderPosition(offset: scroll.contentOffset.y,
                                                    contentHeight: scroll.contentSize.height,
                                                    viewportHeight: scroll.bounds.height,
                                                    topInset: scroll.adjustedContentInset.top,
                                                    bottomInset: scroll.adjustedContentInset.bottom),
                  active || position != lastPosition else { return }
            lastPosition = position
            changed?(position, active)
        }

        func detach() {
            observations.removeAll()
            owner = nil
            userScrolled = false
            lastPosition = nil
        }
    }
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }
    func updateUIView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.detach()
        view.changed = nil
    }
}

private struct PushSheetSize: ViewModifier {
    let height: CGFloat
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.presentationDetents([.height(height), .large]).presentationDragIndicator(.visible)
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
                    ForYouIcon(name: "AlphaPushBack", size: 24).frame(width: 44, height: 44)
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
    let url: URL?

    var body: some View {
        GeometryReader { geometry in
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Image("AlphaPushPlaceholder").resizable().scaledToFill()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .accessibilityHidden(true)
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

private struct ForYouLanguage: Sendable {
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
              let data = UserDefaults.standard.data(forKey: "nuri.alpha0.push.history.v1.\(userID)"),
              let history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return history
    }

    func persist(userID: String) {
        guard ForYouReference.validID(userID), let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: "nuri.alpha0.push.history.v1.\(userID)")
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
    }
    struct Source: Sendable {
        let title: String?
        let url: URL
        var publisher: String?
        var thumbnail: URL?
    }

    var item: ForYouItem
    var sections: [Section] = []
    var venue: PushVenue?
    var links: [Source] = []
    var sourceAvailable = true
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
            case .localActivity:
                let path = query(kind.endpoint, [("locale", language.code)])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                let cards = response.state == "ready" ? response.items?.prefix(6).compactMap { article($0, kind: kind)?.item } ?? [] : []
                return .cards(kind, cards, false)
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
            return ForYouItem(reference: reference(target, kind: kind, id: id), title: title,
                             source: clean(target.source_label), seenAt: sent)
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
            card = try await AlphaAPI().get(reference.kind.endpoint + "/" + itemID, token: token)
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
                result?.sections = [.init(title: language.copy("Key points", "本期重点", "本期重點"), body: synopsis)]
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
            if card.source_index != nil { result.links = [] }
            var seen = Set(result.links.map(\.url))
            for source in card.source_index ?? [] {
                guard let id = source.source_id, let url = dailyPostURL(source.url) else { continue }
                let link = ForYouArticle.Source(title: clean(source.title) ?? clean(source.label), url: url,
                                                publisher: clean(source.publisher), thumbnail: safeURL(source.thumbnail_url))
                indexed[id] = link
                if seen.insert(url).inserted { result.links.append(link) }
            }
            let assets = Dictionary((card.assets ?? []).map { ($0.asset_id, $0) }, uniquingKeysWith: { first, _ in first })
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
                    return url
                }
            }
        }
        let locales = kind == .personalized ? [card.preferred_locale, card.locale] : [card.locale]
        result.item.contentLanguage = locales.compactMap { $0 }
            .first { ["en", "zh-CN", "zh-TW"].contains($0) }
        let day = Self.dateOnly(card.day ?? "") ? Self.stamp(card.day.map { $0 + "T00:00:00Z" }) : nil
        result.item.published = Self.stamp(card.push_published_at) ?? day ?? result.item.published
        result.item.hasNarration = result.narrationText != nil
        return result
    }

    private func decodeArticle(_ card: ForYouWireCard, kind: ForYouKind, context: ForYouReference?) -> ForYouArticle? {
        guard let id = ForYouReference.optionalID(card.id),
              card.isMock != true, card.is_mock != true, card.withdrawn != true,
              !["expired", "withdrawn", "unavailable", "removed", "retracted", "blocked"].contains(card.status ?? ""),
              !["expired", "withdrawn", "unavailable"].contains(card.resource_status ?? "") else { return nil }
        var ref = context ?? reference(card, kind: kind, id: id)
        if ref.kind == .personalized && ref.template == nil { ref.template = card.template ?? card.push_template }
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
            let cover = safeURL(card.source_url) == nil ? nil : socialThumbnail(card.thumbnail_url) ?? socialThumbnail(card.image_url)
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary, image: cover, source: source,
                                                 published: Self.stamp(card.published_at)),
                                 sections: takeaways.isEmpty ? fullSections : takeaways, links: links)
        case .dailyVideo:
            guard let title = clean(card.display_title, limit: 360) ?? clean(card.title, limit: 360),
                  let videoID = card.video_id, videoID.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil,
                  let video = verifiedYouTube(card.source_url, id: videoID) else { return nil }
            let summary = clean(card.key_points) ?? clean(card.summary)
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary,
                image: URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"), source: clean(card.channel),
                published: Self.stamp(card.published_at)),
                links: [.init(title: clean(card.channel), url: video)])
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
              clean(card.age_label) != nil, clean(card.match_reason) != nil, let description = clean(card.description),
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
        let place = card.location.flatMap { location -> PushVenue? in
            guard location.isMock != true, clean(location.address) == address, clean(location.name) == venue else { return nil }
            return location
        } ?? PushVenue(id: reference.itemID, name: venue, address: address)
        let links: [ForYouArticle.Source] = [.init(title: source, url: event)] +
            (officialEventURL(card.registration_url).map { [.init(title: language.copy("Registration", "报名", "報名"), url: $0)] } ?? [])
        return ForYouArticle(item: ForYouItem(reference: reference, title: title, summary: clean(card.summary), image: image, source: source),
                             sections: [.init(title: nil, body: details), .init(title: nil, body: description)], venue: place, links: links)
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
                  let region = clean(recall.region), let noticeID = clean(recall.official_notice_id),
                  let updated = clean(recall.updated_at),
                  let notice = officialEventURL(recall.notice_url), let risk = clean(recall.risk),
                  let product = clean(recall.product_name), let manufacturer = clean(recall.manufacturer),
                  let model = clean(recall.model), let status = clean(recall.status),
                  let batches = recall.batches, !batches.isEmpty,
                  let steps = recall.action_steps, !steps.isEmpty else { return nil }
            details = [.init(title: product, body: [region, noticeID, updated, manufacturer, model, status, batches.joined(separator: ", ")].joined(separator: "\n"))] + steps.compactMap { section($0) }
            links = [.init(title: product, url: notice)]
            if let action = officialEventURL(recall.action_url) { links.append(.init(title: language.copy("Recall instructions", "召回处理说明", "召回處理說明"), url: action)) }
            return ForYouArticle(item: ForYouItem(reference: reference, title: title, summary: risk, image: image, source: source),
                                 sections: details, links: links)
        }
        if reference.template == "U3" || card.original_media?.kind == "podcast" {
            guard let original = card.original_media, original.kind == "podcast", original.source_verified == true,
                  let url = safeURL(original.url), let episode = clean(original.title), clean(original.publisher) != nil else { return nil }
            source = clean(original.publisher)
            links = [.init(title: episode, url: url)] + links.filter { $0.url != url }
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
                         publisher: clean(item.publisher), thumbnail: safeURL(item.thumbnail_url))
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
    let push_block_id: String?
    let title: String?
    let body: String?
    let text: String?
}

private struct ForYouWireSource: Decodable, Sendable {
    let source_id: String?
    let publisher: String?
    let thumbnail_url: String?
    let url: String?
    let title: String?
    let label: String?
    let chinese_guide: String?
}

private struct ForYouWireCard: Decodable, Sendable {
    struct LongForm: Decodable, Sendable {
        let sections: [ForYouWireSection]?
    }
    struct Recall: Decodable, Sendable {
        let source_verified: Bool?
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
    @State private var repeatOne = false
    @State private var advanced = false
    @State private var retry = 0

    private var language: ForYouLanguage { service.language }
    private var entries: [ForYouItem] {
        var keys = Set<String>()
        return ([initial.item] + today + discovered).filter { $0.canListen && keys.insert($0.id).inserted }
    }
    private var item: ForYouItem { entries.first { $0.id == selectionID } ?? initial.item }
    private var timelineRatio: CGFloat {
        guard playback.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, playback.position / playback.duration)))
    }
    private var playLabel: String {
        if playback.failed { return language.copy("Try again", "重试", "重試") }
        return playback.playing ? language.copy("Pause", "暂停", "暫停") : language.copy("Play", "播放", "播放")
    }

    private var narrationLabel: String {
        switch playback.neural {
        case true?: return language.copy("AI narration", "AI 朗读", "AI 朗讀")
        case false?: return language.copy("On-device narration", "设备朗读", "裝置朗讀")
        case nil: return language.copy("Nuri narration", "Nuri 朗读", "Nuri 朗讀")
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    ForYouCover(url: item.image)
                        .frame(height: min(geometry.size.width * 1.15, 460))
                        .overlay(alignment: .bottom) {
                            GeometryReader { cover in
                                LinearGradient(colors: [.clear, ForYouColor.player], startPoint: .top, endPoint: .bottom)
                                    .frame(height: cover.size.height * 0.4)
                                    .frame(maxHeight: .infinity, alignment: .bottom)
                            }
                        }
                    information
                        .padding(.horizontal, 24)
                        .padding(.top, 18)
                        .padding(.bottom, max(28, geometry.safeAreaInsets.bottom))
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .overlay(alignment: .topTrailing) {
                button(label: language.copy("Close listening mode", "关闭听力模式", "關閉聽力模式"), action: {
                    playback.stop()
                    onClose()
                }) {
                    ForYouIcon(name: "AlphaPushClose")
                }
                .background(.white.opacity(0.40), in: Circle())
                .padding(.trailing, 12)
                .padding(.top, 8)
                .accessibilityIdentifier("push-player-close")
            }
        }
        .background(ForYouColor.player.ignoresSafeArea())
        .foregroundStyle(ForYouColor.ink)
        .accessibilityIdentifier("alpha-push-player")
        .task(id: item.id + ":" + preferredVoice.rawValue + ":" + String(retry)) {
            await loadSelected()
        }
        .task {
            if today.isEmpty { discovered = await service.availableNarrationItems(userID) }
        }
        .onChange(of: repeatOne) { _ in applyRepeatMode() }
        .onChange(of: entries.count) { _ in applyRepeatMode() }
        .onDisappear { playback.stop() }
    }

    private var information: some View {
        VStack(spacing: 0) {
            ZStack {
                ForEach(entries) { track in
                    ForYouFont.text(track.title, size: 24, lineHeight: 34, weight: .bold)
                        .hidden().accessibilityHidden(true)
                }
                ForYouFont.text(item.title, size: 24, lineHeight: 34, weight: .bold)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 8)
            ForYouFont.text(item.reference.label(language) + " · " + narrationLabel,
                            size: 12, lineHeight: 20)
                .foregroundStyle(ForYouColor.quiet)
            progress
                .padding(.top, 7)
            HStack {
                timeLabel(clockLabel(playback.position))
                Spacer()
                timeLabel(clockLabel(playback.duration))
            }
            .padding(.top, -4)
            controls.padding(.top, 16)
            if playback.failed {
                Text(language.copy("Narration could not start. Tap to try again.", "暂时无法朗读，点按钮重试。", "暫時無法朗讀，點按鈕重試。"))
                    .font(.system(size: 14))
                    .foregroundStyle(ForYouColor.plum)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
            }
            playlist
        }
    }

    private var progress: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(ForYouColor.ink.opacity(36 / 255)).frame(height: 3)
                Capsule().fill(ForYouColor.plum).frame(width: geometry.size.width * timelineRatio, height: 3)
                Circle().fill(ForYouColor.plum).frame(width: 12, height: 12)
                    .offset(x: geometry.size.width * timelineRatio - 6)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded {
                guard playback.duration > 0, geometry.size.width > 0 else { return }
                playback.seek(Double($0.location.x / geometry.size.width) * playback.duration)
            })
        }
        .frame(height: 30)
        .accessibilityLabel(language.copy("Playback progress", "播放进度", "播放進度"))
        .accessibilityValue(clockLabel(playback.position))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: playback.seek(playback.position + 15)
            case .decrement: playback.seek(playback.position - 15)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("push-player-progress")
    }

    private var controls: some View {
        HStack(spacing: 0) {
            button(label: language.copy("Playback speed", "播放速度", "播放速度"), width: 52, action: playback.changeSpeed) {
                let rate = playback.rate
                Text((rate == 1 || rate == 2 ? String(format: "%.1f", rate) : rate.formatted()) + "×")
                    .font(.system(size: 16, weight: .medium))
            }
            .accessibilityIdentifier("push-player-speed")
            Spacer(minLength: 4)
            button(label: language.copy("Back 15 seconds", "后退 15 秒", "倒退 15 秒")) {
                playback.seek(playback.position - 15)
            } content: { ForYouIcon(name: "AlphaPushJumpBack", size: 24) }
            .disabled(playback.duration == 0)
            .opacity(playback.duration == 0 ? 0.45 : 1)
            Spacer(minLength: 4)
            button(label: playLabel, width: 72, height: 72, action: togglePlayback) {
                if playback.loading {
                    ProgressView().tint(.white)
                } else if playback.playing {
                    ForYouIcon(name: "AlphaPushPause", size: 24)
                } else {
                    Image(systemName: playback.failed ? "arrow.clockwise" : "play.fill")
                        .font(.system(size: 25)).foregroundStyle(.white)
                }
            }
            .background(ForYouColor.plum, in: Circle())
            .disabled(playback.loading)
            .accessibilityIdentifier("push-player-play")
            Spacer(minLength: 4)
            button(label: language.copy("Forward 15 seconds", "快进 15 秒", "快轉 15 秒")) {
                playback.seek(playback.position + 15)
            } content: { ForYouIcon(name: "AlphaPushJumpAhead", size: 24) }
            .disabled(playback.duration == 0)
            .opacity(playback.duration == 0 ? 0.45 : 1)
            Spacer(minLength: 4)
            button(label: repeatOne ? language.copy("Repeat one", "单篇循环", "單篇循環")
                                    : language.copy("Repeat playlist", "列表循环", "清單循環")) {
                repeatOne.toggle()
            } content: {
                ZStack {
                    ForYouIcon(name: "AlphaPushRepeat", size: 24)
                    if repeatOne {
                        Text("1").font(.system(size: 9)).foregroundStyle(ForYouColor.ink)
                            .padding(.horizontal, 2).background(ForYouColor.player)
                    }
                }
            }
            .accessibilityAddTraits(repeatOne ? .isSelected : [])
            .accessibilityIdentifier("push-player-repeat")
        }
    }

    private var playlist: some View {
        VStack(spacing: 6) {
            HStack {
                Text(language.copy("Playlist", "播放列表", "播放清單"))
                    .font(.system(size: 14, weight: .bold))
                Spacer()
                timeLabel(language.code == "en" ? String(entries.count) : "\(entries.count) 篇")
            }
            .padding(.top, 24)
            .padding(.bottom, 6)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                Button {
                    if item.id == entry.id {
                        togglePlayback()
                    } else {
                        changeTrack(entry.id, automatic: false)
                    }
                } label: {
                    HStack(spacing: 12) {
                        ForYouCover(url: entry.image).frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 5) {
                            ForYouFont.text(entry.title, size: 14, lineHeight: 20, weight: .bold, limit: 2)
                            timeLabel(entry.reference.label(language))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if item.id == entry.id { timeLabel(playbackStatus) }
                    }
                    .padding(12)
                    .frame(minHeight: 76)
                    .background(item.id == entry.id ? ForYouColor.playlistSelection : .clear,
                                in: RoundedRectangle(cornerRadius: 18))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.id == entry.id ? .isSelected : [])
                .accessibilityIdentifier("push-player-track-\(index)")
            }
        }
    }

    private var playbackStatus: String {
        if playback.loading { return language.copy("Preparing", "准备中", "準備中") }
        return playback.playing ? language.copy("Playing", "正在播放", "正在播放") : language.copy("Paused", "已暂停", "已暫停")
    }

    private func timeLabel(_ title: String) -> some View {
        ForYouFont.text(title, size: 12, lineHeight: 20).foregroundStyle(ForYouColor.quiet)
    }

    private func button<Content: View>(label: String, width: CGFloat = 44, height: CGFloat = 44,
                                       action: @escaping () -> Void, @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) { content().frame(width: width, height: height).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func changeTrack(_ id: String, automatic: Bool) {
        playback.stop()
        advanced = automatic
        selectionID = id
    }

    private func togglePlayback() {
        if playback.failed { retry += 1 } else { playback.toggle() }
    }

    private func applyRepeatMode() {
        playback.setRepeating(repeatOne || entries.count <= 1)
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
            let generated = service.aiAllowed
                ? try? await service.narrationFile(text, locale: locale, voice: selectedVoice) : nil
            guard !Task.isCancelled, target.id == item.id, playback.isPreparing(preparation) else {
                if let generated { try? FileManager.default.removeItem(at: generated) }
                return
            }
            playback.prepare(text, language: locale == "en" ? "en-US" : locale, voice: selectedVoice, generated: generated,
                             title: language.copy("Read aloud", "内容朗读", "內容朗讀"),
                             allowBackground: allowBackground, onEnd: {
                let list = entries
                guard !repeatOne, list.count > 1, let index = list.firstIndex(where: { $0.id == target.id }) else { return }
                changeTrack(list[(index + 1) % list.count].id, automatic: true)
            })
            applyRepeatMode()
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
    private var repeats = false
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
            audioPlayer.numberOfLoops = repeats ? -1 : 0
            player = audioPlayer
            duration = audioPlayer.duration
            installRemoteCommands(title)
            if allowBackground || UIApplication.shared.applicationState == .active {
                if !audioPlayer.play() { fail(); return }
            }
            tick()
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            fail()
        }
    }

    func setRepeating(_ value: Bool) {
        repeats = value
        player?.numberOfLoops = value ? -1 : 0
    }

    func toggle() {
        setPlaying(!playing)
    }

    private func setPlaying(_ value: Bool) {
        guard let player else { return }
        if value, !player.isPlaying {
            if position >= duration { player.currentTime = 0 }
            if !player.play() { fail(); return }
        } else if !value {
            player.pause()
        }
        tick()
    }

    func seek(_ seconds: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(duration, max(0, seconds))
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
        timer?.invalidate()
        timer = nil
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
