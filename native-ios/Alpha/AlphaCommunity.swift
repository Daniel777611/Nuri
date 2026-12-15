import SwiftUI

@MainActor
struct AlphaCommunity: View {
    let chinese: Bool
    private let language: String
    private let canShareQuestion: () -> Bool
    private let service: AlphaBottleService
    private let friends: AlphaFriendsService
    private let accountID: String?
    private let accountName: String
    private let profilePhotoURL: URL?
    private let onAccount: (() -> Void)?
    @State private var page: AlphaCommunityPage = .questions
    @State private var mine: AlphaBottlePreview<AlphaBottleQuestion> = .loading
    @State private var received: AlphaBottlePreview<AlphaBottleDelivery> = .loading
    @State private var composing = false
    @State private var editingProfile = false
    @State private var previewRevision = UUID()

    init(
        token: String,
        chinese: Bool,
        language: String? = nil,
        accountID: String? = nil,
        accountName: String = "",
        profilePhotoURL: URL? = nil,
        onAccount: (() -> Void)? = nil,
        canShareQuestion: @escaping () -> Bool = { false },
        onUnauthorized: @escaping () -> Void
    ) {
        self.chinese = chinese
        let accountLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultChinese = AlphaLanguage.serverCode == "zh-TW" ? "zh-TW" : "zh-CN"
        self.language = accountLanguage.flatMap { $0.isEmpty ? nil : $0 } ?? (chinese ? defaultChinese : "en")
        self.canShareQuestion = canShareQuestion
        self.accountID = accountID
        self.accountName = accountName
        self.profilePhotoURL = profilePhotoURL
        self.onAccount = onAccount
        friends = AlphaFriendsService(token: token, accountID: accountID, onUnauthorized: onUnauthorized)
        service = AlphaBottleService(token: token, onUnauthorized: onUnauthorized, language: self.language,
                                    aiAllowed: canShareQuestion)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { geometry in
                TabView(selection: $page) {
                    questionCard(top: AlphaCommunityPage.questions.topPadding(for: geometry.size.height))
                        .tag(AlphaCommunityPage.questions)
                    AlphaFriendsCard(service: friends, language: language, accountID: accountID, accountName: accountName,
                                     aiAllowed: canShareQuestion,
                                     top: AlphaCommunityPage.friends.topPadding(for: geometry.size.height))
                        .tag(AlphaCommunityPage.friends)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .accessibilityIdentifier("alpha0-community-pager")
            }
            pageDots
        }
        .foregroundStyle(AlphaBottleStyle.ink)
        .background { AlphaBottleBackdrop(hub: true) }
        .navigationBarHidden(true)
        .accessibilityIdentifier("alpha0-community-hub")
        .task { await loadPreviews() }
        .sheet(isPresented: $editingProfile) {
            AlphaCommunityProfileEditor(token: service.token, language: language, onUnauthorized: service.onUnauthorized) {
                Task { await loadPreviews() }
            }
        }
        .sheet(isPresented: $composing) {
            AlphaCommunityCompose(
                target: .question,
                token: service.token,
                language: language,
                canShareQuestion: canShareQuestion,
                onUnauthorized: service.onUnauthorized
            ) { _ in
                Task { await loadPreviews() }
            }
        }
    }

    private var header: some View {
        HStack {
            Text(t("社区", "Community"))
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(AlphaBottleStyle.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button {
                if let onAccount { onAccount() }
                else { editingProfile = true }
            } label: {
                AsyncImage(url: profilePhotoURL) { phase in
                    if let photograph = phase.image {
                        photograph.resizable().scaledToFill()
                    } else {
                        ZStack {
                            Circle().fill(AlphaBottleStyle.purple)
                            if let initial = accountName.trimmingCharacters(in: .whitespacesAndNewlines).first {
                                Text(String(initial).uppercased()).font(.system(size: 18, weight: .medium))
                            } else {
                                Image(systemName: "person").font(.system(size: 14, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                    }
                }
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t("打开设置", "Open settings"))
            .accessibilityIdentifier("alpha0-community-profile")
        }
        .padding(.leading, 28)
        .padding(.trailing, 23)
        .frame(height: 60)
    }

    private func questionCard(top: CGFloat) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 12) {
                VStack(spacing: 28) {
                    Image("AlphaCommunityMascot")
                        .resizable().scaledToFit()
                        .frame(width: 146, height: 180)
                        .accessibilityHidden(true)
                    Text(t("把问题交给有经历的人", "Get advice from other parents"))
                        .font(.system(size: 18))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 260, alignment: .top)
                AlphaFriendsButton(t("向家长提问", "Ask parents")) { composing = true }
                    .accessibilityIdentifier("alpha0-community-ask")
                Rectangle().fill(AlphaBottleStyle.purple.opacity(0.20)).frame(height: 1)
                NavigationLink {
                    AlphaMyBottles(chinese: chinese, service: service).navigationBarHidden(false)
                } label: {
                    previewRow(title: t("我的问题", "My questions"), body: mineBody, note: mineNote)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("alpha0-community-my-questions")
                NavigationLink {
                    AlphaReceivedBottles(chinese: chinese, language: language, service: service) {
                        await loadPreviews()
                    }
                    .navigationBarHidden(false)
                } label: {
                    previewRow(title: t("收到问题", "Received questions"), body: receivedBody, note: receivedNote)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("alpha0-community-received")
            }
            .padding(.horizontal, 24)
            .padding(.top, top)
            .padding(.bottom, 16)
        }
        .refreshable { await loadPreviews() }
        .modifier(AlphaCommunityHubCard())
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private var pageDots: some View {
        ZStack(alignment: .bottom) {
            Image(page == .questions ? "AlphaCommunityQuestionDots" : "AlphaCommunityFriendsDots")
                .resizable()
                .frame(width: 30, height: 9)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                ForEach(AlphaCommunityPage.allCases, id: \.self) { target in
                    Button {
                        withAnimation { page = target }
                    } label: {
                        Rectangle().fill(Color.clear).frame(width: 44, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(target == .questions ? t("漂流瓶", "Questions") : t("育儿好友", "Parent friends"))
                    .accessibilityAddTraits(target == page ? .isSelected : [])
                    .accessibilityIdentifier("alpha0-community-dot-\(target.rawValue)")
                }
            }
        }
        .frame(height: 9, alignment: .bottom)
        .padding(.top, 4)
        .padding(.bottom, 4)
    }

    private var mineBody: String {
        switch mine {
        case .loading: return t("正在加载…", "Loading…")
        case .failed: return t("加载失败，点开重试", "Couldn’t load. Tap to retry.")
        case .loaded(let item): return item?.body ?? t("还没有发出漂流瓶", "No bottles sent yet")
        }
    }

    private var mineNote: String? {
        guard case .loaded(let question?) = mine else { return nil }
        let count = question.replyCount
        return count > 0 ? t("\(count) 位家长分享了经验", count == 1 ? "1 parent replied" : "\(count) parents replied") : t("等待回复", "Waiting for replies")
    }

    private var receivedBody: String {
        switch received {
        case .loading: return t("正在加载…", "Loading…")
        case .failed: return t("加载失败，点开重试", "Couldn’t load. Tap to retry.")
        case .loaded(let item): return item?.question.body ?? t("暂时没有新的问题", "No new questions")
        }
    }

    private var receivedNote: String? {
        guard case .loaded(let delivery?) = received else { return nil }
        let name = delivery.question.parentName(chinese: chinese)
        return t("\(name)想听听你的意见", "\(name) would like your thoughts")
    }

    private func previewRow(title: String, body: String, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                AlphaBottleIcon()
                Text(title).font(.system(size: 16))
            }
            .frame(minHeight: 24)
            Text(body).font(.system(size: 14)).foregroundStyle(AlphaBottleStyle.secondary)
                .lineLimit(1)
                .frame(minHeight: 22)
            if let note {
                Text(note).font(.system(size: 12)).foregroundStyle(AlphaBottleStyle.secondary).lineLimit(1)
            }
        }
        .padding(.trailing, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, minHeight: 80, alignment: .topLeading)
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.right").font(.system(size: 12))
                .foregroundStyle(AlphaBottleStyle.purple)
                .frame(width: 16)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    private func loadPreviews() async {
        let revision = UUID()
        previewRevision = revision
        async let own = service.preview("/me/questions", type: AlphaBottleQuestion.self)
        async let waiting = service.preview("/me/question-deliveries", query: ["tab": "waiting"], type: AlphaBottleDelivery.self)
        let (ownResult, waitingResult) = await (own, waiting)
        guard !Task.isCancelled, revision == previewRevision else { return }
        mine = ownResult
        received = waitingResult
    }

    private func t(_ zh: String, _ en: String) -> String {
        language == "zh-TW" ? AlphaFriendCopy.traditional(zh) : chinese ? zh : en
    }
}

enum AlphaCommunityPage: Int, CaseIterable {
    case questions, friends

    func topPadding(for height: CGFloat) -> CGFloat {
        let top: CGFloat = self == .friends ? 88 : 68
        let fixedContent: CGFloat = self == .friends ? 528 : 535
        guard height.isFinite, height > 0 else { return top }
        return max(16, min(top, height - 4 - fixedContent))
    }
}

struct AlphaCommunityHubCard: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28)
        content
            .background {
                shape.fill(.thinMaterial).overlay { shape.fill(.white.opacity(0.5)) }
            }
            .clipShape(shape)
            .shadow(color: Color(red: 92 / 255, green: 86 / 255, blue: 98 / 255).opacity(0.18),
                    radius: 7.5, y: 1)
    }
}

private struct AlphaMyBottles: View {
    let chinese: Bool
    let service: AlphaBottleService
    @State private var search = ""
    @State private var filter = ""
    @FocusState private var searching: Bool

    private var searchTerm: String {
        String(search.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(100))
    }

    private var emptyMessage: String {
        if filter.isEmpty { return chinese ? "还没有漂流瓶" : "No bottles yet" }
        return chinese ? "没有找到匹配的问题" : "No matching questions"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AlphaBottleStyle.secondary)
                    .accessibilityHidden(true)
                TextField(chinese ? "搜索" : "Search", text: $search)
                    .focused($searching)
                    .submitLabel(.search)
                    .onSubmit {
                        filter = searchTerm
                        searching = false
                    }
                    .textFieldStyle(.plain)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("alpha0-community-question-search")
                if !search.isEmpty {
                    Button {
                        search = ""
                        filter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(AlphaBottleStyle.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(chinese ? "清除搜索" : "Clear search")
                    .accessibilityIdentifier("alpha0-community-question-search-clear")
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .background(.white.opacity(0.8), in: Capsule())
            .padding(.horizontal, 14)
            .padding(.top, 12)
            AlphaBottleList(chinese: chinese, service: service, route: "/me/questions", query: ["q": filter],
                            empty: emptyMessage) { (_: AlphaBottlePage<AlphaBottleQuestion>?) in
                EmptyView()
            } row: { question, _ in
                NavigationLink {
                    AlphaBottleReplies(question: question, chinese: chinese, service: service)
                } label: {
                    AlphaBottleQuestionCard(question: question, chinese: chinese)
                }
                .buttonStyle(.plain)
            }
        }
        .background { AlphaBottleBackdrop() }
        .navigationTitle(chinese ? "我的问题" : "My questions")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: searchTerm) { [term = searchTerm] in
            guard term != filter else { return }
            if !term.isEmpty { try? await Task.sleep(nanoseconds: 300_000_000) }
            guard !Task.isCancelled else { return }
            filter = term
        }
    }
}

private struct AlphaReceivedBottles: View {
    enum Tab: String, CaseIterable {
        case waiting, replied, locked
        func label(_ chinese: Bool) -> String {
            switch self {
            case .waiting: return chinese ? "待回复" : "Waiting"
            case .replied: return chinese ? "已回复" : "Replied"
            case .locked: return chinese ? "已关闭" : "Closed"
            }
        }
    }

    let chinese: Bool
    let language: String
    let service: AlphaBottleService
    let onAnswered: () async -> Void
    @State private var tab = Tab.waiting
    @State private var respondingTo: AlphaBottleDelivery?

    var body: some View {
        VStack(spacing: 0) {
            Picker(chinese ? "收到的问题" : "Received questions", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { entry in Text(entry.label(chinese)).tag(entry) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14).padding(.top, 12)
            AlphaBottleList(chinese: chinese, service: service, route: "/me/question-deliveries", query: ["tab": tab.rawValue],
                            empty: chinese ? "这里还没有问题" : "No questions here yet") { (_: AlphaBottlePage<AlphaBottleDelivery>?) in
                EmptyView()
            } row: { delivery, _ in
                VStack(spacing: 6) {
                    NavigationLink {
                        AlphaBottleReplies(question: delivery.question, chinese: chinese, service: service)
                    } label: {
                        AlphaBottleQuestionCard(question: delivery.question, chinese: chinese)
                    }
                    .buttonStyle(.plain)
                    if tab == .waiting, delivery.isWaiting {
                        Button(chinese ? "回复这个问题" : "Answer this question") {
                            respondingTo = delivery
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("alpha0-community-answer-\(delivery.id)")
                    }
                }
            }
        }
        .background { AlphaBottleBackdrop() }
        .navigationTitle(chinese ? "收到问题" : "Received questions")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $respondingTo) { delivery in
            AlphaCommunityCompose(
                target: .response(deliveryID: delivery.id, question: delivery.question.body, expectedVersion: delivery.version),
                token: service.token,
                language: language,
                canShareQuestion: { false },
                onUnauthorized: service.onUnauthorized
            ) { _ in
                tab = .replied
                Task { await onAnswered() }
            }
        }
    }
}

private struct AlphaBottleReplies: View {
    let question: AlphaBottleQuestion
    let chinese: Bool
    let service: AlphaBottleService
    var focusReplyID: String?
    var onTargetAppear: (() async -> Void)?

    var body: some View {
        AlphaBottleList(chinese: chinese, service: service, route: "/questions/\(question.id)/replies", query: [:],
                        empty: chinese ? "还没有家长回复" : "No replies yet",
                        focusID: focusReplyID, onTargetAppear: onTargetAppear,
                        replyTarget: { $0.postTarget(forQuestion: question.id) },
                        translation: .init(questionID: question.id, original: { $0.body })) { (page: AlphaBottlePage<AlphaBottleReply>?) in
            AlphaBottleQuestionCard(question: page?.question ?? question, chinese: chinese, expanded: true)
            if let thread = page?.allThread, thread.commentCount > 0 {
                NavigationLink {
                    AlphaBottleComments(questionID: question.id, threadID: thread.id, chinese: chinese, service: service)
                } label: {
                    Label(chinese ? "查看公开回复" : "View replies to everyone", systemImage: "text.bubble")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 14)
                        .modifier(AlphaBottleCard())
                }
                .buttonStyle(.plain)
            }
        } row: { reply, translation in
            VStack(alignment: .leading, spacing: 12) {
                AlphaBottleAuthorLine(parent: reply.author, anonymized: reply.anonymous,
                                      myLabel: reply.isMine ? (chinese ? "我的回复" : "My reply") : nil,
                                      chinese: chinese, origin: service.origin)
                AlphaBottleReplyText(original: reply.body, translation: translation)
                if UUID(uuidString: reply.threadID) != nil && (reply.commentCount > 0 || reply.canComment) {
                    NavigationLink {
                        AlphaBottleComments(questionID: question.id, threadID: reply.threadID, chinese: chinese, service: service)
                    } label: {
                        Text(reply.commentCount == 0
                             ? AlphaFriendCopy(language: service.language)("回复", "Reply")
                             : AlphaFriendCopy(language: service.language)("查看回复 · \(reply.commentCount)", "View replies · \(reply.commentCount)"))
                            .font(.footnote)
                            .foregroundStyle(AlphaBottleStyle.purple)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("alpha-community-reply-thread-\(reply.id)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .modifier(AlphaBottleCard())
        }
        .navigationTitle(chinese ? "漂流瓶回复" : "Bottle replies")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AlphaBottleComments: View {
    let questionID: String
    let threadID: String
    let chinese: Bool
    let service: AlphaBottleService
    var focusCommentID: String?
    var onTargetAppear: (() async -> Void)?

    var body: some View {
        AlphaBottleList(chinese: chinese, service: service, route: "/questions/\(questionID)/reply-threads/\(threadID)/comments", query: [:],
                        empty: chinese ? "此线程暂时没有回复" : "No comments in this thread", oldestFirst: true,
                        focusID: focusCommentID, onTargetAppear: onTargetAppear,
                        replyTarget: { $0.postTarget(forQuestion: questionID, thread: threadID) },
                        translation: .init(questionID: questionID, threadID: threadID,
                                           original: { $0.body })) { (_: AlphaBottlePage<AlphaBottleComment>?) in
            EmptyView()
        } row: { comment, translation in
            VStack(alignment: .leading, spacing: 10) {
                AlphaBottleAuthorLine(parent: comment.author, anonymized: comment.author?.anonymous == true,
                                      myLabel: comment.isMine ? (chinese ? "你的回复" : "Your reply") : nil,
                                      chinese: chinese, origin: service.origin)
                AlphaBottleReplyText(original: comment.body, translation: translation)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).modifier(AlphaBottleCard())
        }
        .navigationTitle(chinese ? "漂流瓶回复" : "Bottle replies")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AlphaBottleReplyText: View {
    let original: String
    let translation: AlphaBottleTranslationDisplay?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(translation?.body ?? original).textSelection(.enabled)
            if let translation {
                Button(translation.label, action: translation.action)
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(AlphaBottleStyle.secondary)
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
    }
}

private struct AlphaBottleTranslationRoute<Item> {
    let questionID: String
    var threadID: String?
    let original: (Item) -> String
}

private struct AlphaBottleTranslationDisplay {
    let body: String?
    let label: String
    let action: () -> Void
}

private struct AlphaBottleTranslationScope: Equatable {
    let token: String
    let questionID: String
    let threadID: String?
    let language: String
}

private struct AlphaBottleTranslationItem: Equatable {
    let id: String
    let original: String
}

private struct AlphaBottleTranslationWork: Equatable {
    let scope: AlphaBottleTranslationScope
    let items: [AlphaBottleTranslationItem]
    let pageRevision: UUID
    let retryRevision: Int
}

private enum AlphaBottleTranslationResult {
    case original
    case translated(String)
    case failed
}

private struct AlphaBottleTranslationEntry {
    let item: AlphaBottleTranslationItem
    let result: AlphaBottleTranslationResult
    var showOriginal = false
}

@MainActor
private struct AlphaBottleList<Item: Decodable & Identifiable, Header: View, Row: View>: View where Item.ID == String {
    let chinese: Bool
    let service: AlphaBottleService
    let route: String
    let query: [String: String]
    let empty: String
    var oldestFirst = false
    var focusID: String?
    var onTargetAppear: (() async -> Void)?
    var replyTarget: ((AlphaBottlePage<Item>) -> AlphaBottlePostTarget?)?
    var translation: AlphaBottleTranslationRoute<Item>?
    @ViewBuilder let header: (AlphaBottlePage<Item>?) -> Header
    @ViewBuilder let row: (Item, AlphaBottleTranslationDisplay?) -> Row
    @Environment(\.scenePhase) private var scenePhase
    @State private var latestPage: AlphaBottlePage<Item>?
    @State private var items: [Item] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var failureWasRefresh = false
    @State private var generation = UUID()
    @State private var activeQuery: [String: String]?
    @State private var scrolledToFocus = false
    @State private var targetWasShown = false
    @State private var scrollToCommentID: String?
    @State private var translationCache: [String: AlphaBottleTranslationEntry] = [:]
    @State private var translatedScope: AlphaBottleTranslationScope?
    @State private var translationRetryRevision = 0
    @State private var permissionForPage: UUID?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    content
                }
                .onChange(of: items.map(\.id)) { ids in
                    if let sentID = scrollToCommentID, ids.contains(sentID) {
                        scrollToCommentID = nil
                        proxy.scrollTo(sentID, anchor: .bottom)
                    } else if let focusID, !scrolledToFocus, ids.contains(focusID) {
                        scrolledToFocus = true
                        proxy.scrollTo(focusID, anchor: .center)
                    }
                }
            }
            if let latestPage, let destination = replyTarget?(latestPage) {
                AlphaBottleCommentComposer(target: destination, service: service) { commentID in
                    if oldestFirst { scrollToCommentID = commentID }
                    await load(reset: true)
                }
                .id(destination)
            }
        }
        .foregroundStyle(AlphaBottleStyle.ink)
        .background { AlphaBottleBackdrop() }
        .task(id: query) { await load(reset: true) }
        .task(id: translationWork) { [work = translationWork] in await translate(work) }
        .refreshable { await load(reset: true) }
    }

    private var content: some View {
        LazyVStack(spacing: 12) {
            if error == nil || latestPage != nil {
                header(latestPage)
                if focusID == nil, latestPage != nil {
                    Color.clear.frame(height: 0).task { await notifyTargetShown() }
                }
            }
            if oldestFirst { pagination }
            ForEach(oldestFirst ? Array(items.reversed()) : items) { item in
                row(item, translatedText(for: item)).id(item.id).task {
                    if item.id == focusID { await notifyTargetShown() }
                }
            }
            if !oldestFirst { pagination }
            if loading { ProgressView().padding(18) }
            if latestPage != nil && items.isEmpty && cursor == nil && error == nil {
                Text(empty).font(.subheadline).foregroundStyle(AlphaBottleStyle.secondary).padding(20)
            }
            if let error {
                VStack(spacing: 12) {
                    Text(error).font(.footnote)
                    Button(chinese ? "点此重试" : "Retry") {
                        Task { await load(reset: failureWasRefresh || latestPage == nil) }
                    }
                    .frame(minHeight: 44)
                }
                .foregroundStyle(AlphaBottleStyle.secondary)
                .padding(12)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 14)
    }

    private var translationWork: AlphaBottleTranslationWork? {
        guard scenePhase == .active, service.aiAllowed(), let translation,
              UUID(uuidString: translation.questionID) != nil,
              translation.threadID.map({ $0 == "all" || UUID(uuidString: $0) != nil }) ?? true else { return nil }
        let candidates = items.compactMap { item -> AlphaBottleTranslationItem? in
            let original = translation.original(item)
            guard UUID(uuidString: item.id) != nil, !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return AlphaBottleTranslationItem(id: item.id, original: original)
        }
        let scope = AlphaBottleTranslationScope(token: service.token, questionID: translation.questionID,
                                               threadID: translation.threadID, language: service.translationLanguage)
        return AlphaBottleTranslationWork(scope: scope, items: candidates, pageRevision: generation,
                                          retryRevision: translationRetryRevision)
    }

    private func translatedText(for item: Item) -> AlphaBottleTranslationDisplay? {
        guard let scope = translatedScope, let translation, let entry = translationCache[item.id],
              scenePhase == .active, service.aiAllowed(), permissionForPage == generation,
              scope.token == service.token, scope.language == service.translationLanguage,
              scope.questionID == translation.questionID, scope.threadID == translation.threadID,
              entry.item.original == translation.original(item) else { return nil }
        let copy = AlphaFriendCopy(language: scope.language)
        switch entry.result {
        case .original:
            return nil
        case .failed:
            return .init(body: nil, label: copy("重试翻译", "Retry translation")) {
                translationCache.removeValue(forKey: item.id)
                translationRetryRevision += 1
            }
        case .translated(let translated):
            return .init(body: entry.showOriginal ? nil : translated,
                         label: entry.showOriginal ? copy("查看译文", "Show translation") : copy("查看原文", "Show original")) {
                translationCache[item.id]?.showOriginal.toggle()
            }
        }
    }

    private func translate(_ work: AlphaBottleTranslationWork?) async {
        guard let work else {
            guard !Task.isCancelled, translationWork == nil else { return }
            translatedScope = nil
            permissionForPage = nil
            translationCache = [:]
            return
        }
        func isCurrent() -> Bool {
            !Task.isCancelled && scenePhase == .active && service.aiAllowed() && translationWork == work
        }
        guard isCurrent() else { return }
        if permissionForPage != work.pageRevision {
            translationCache = translationCache.filter {
                if case .failed = $0.value.result { return false }
                return true
            }
        }
        if translatedScope != work.scope {
            translatedScope = work.scope
            permissionForPage = nil
            translationCache = [:]
        }
        guard !work.items.isEmpty else { return }
        if permissionForPage != work.pageRevision {
            do {
                let allowed = try await AlphaAPI.retryCommunityTranslation(while: isCurrent) {
                    try await service.autoTranslateMessages()
                }
                guard isCurrent() else { return }
                guard allowed else { translationCache = [:]; return }
                permissionForPage = work.pageRevision
            } catch {
                if isCurrent() { _ = service.message(for: error) }
                return
            }
        }
        let pending = work.items.filter { translationCache[$0.id]?.item != $0 }
        for start in stride(from: 0, to: pending.count, by: 8) {
            guard isCurrent() else { return }
            var batch = Array(pending[start..<min(start + 8, pending.count)])
            // Preserve successful rows. A partial 200 response can ask us to
            // retry just the IDs whose text was returned in the wrong language.
            for attempt in 0...1 {
                guard !batch.isEmpty, isCurrent() else { break }
                do {
                    if attempt > 0 { try await Task.sleep(nanoseconds: 750_000_000) }
                    guard isCurrent() else { return }
                    let response = try await service.translateReplies(batch.map(\.id), scope: work.scope)
                    guard isCurrent() else { return }
                    var retry: [AlphaBottleTranslationItem] = []
                    for item in batch {
                        let result = response.result(for: item)
                        if case .failed = result, attempt == 0 { retry.append(item); continue }
                        translationCache[item.id] = .init(item: item, result: result)
                    }
                    batch = retry
                } catch {
                    guard isCurrent() else { return }
                    if let apiError = error as? AlphaAPIError, apiError.isTransient, attempt == 0 { continue }
                    _ = service.message(for: error)
                    for item in batch {
                        translationCache[item.id] = .init(item: item, result: .failed)
                    }
                    break
                }
            }
        }
    }

    private func notifyTargetShown() async {
        guard !targetWasShown, let onTargetAppear else { return }
        targetWasShown = true
        await onTargetAppear()
    }

    @ViewBuilder
    private var pagination: some View {
        if cursor != nil {
            Button(chinese ? "查看更多" : "Load more") { Task { await load(reset: false) } }
                .frame(minHeight: 44)
                .disabled(loading)
        }
    }

    private func load(reset: Bool) async {
        if reset {
            generation = UUID()
            if activeQuery != query {
                activeQuery = query
                cursor = nil
                latestPage = nil
                items = []
            }
        } else if loading || cursor == nil {
            return
        }
        let operation = generation
        let requestedCursor = reset ? nil : cursor
        loading = true
        error = nil
        defer { if generation == operation { loading = false } }
        do {
            let page: AlphaBottlePage<Item> = try await service.page(route, query: query, cursor: requestedCursor)
            guard !Task.isCancelled, generation == operation else { return }
            if reset {
                items = []
                latestPage = page
            }
            var seen = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            if latestPage == nil { latestPage = page }
            cursor = page.nextCursor
        } catch {
            guard !Task.isCancelled, generation == operation else { return }
            if let failure = error as? AlphaAPIError, case .http(404, _) = failure {
                latestPage = nil
                items = []
                cursor = nil
            }
            failureWasRefresh = reset
            self.error = service.message(for: error)
        }
    }
}

private struct AlphaBottleQuestionCard: View {
    let question: AlphaBottleQuestion
    let chinese: Bool
    var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(question.isMine ? (chinese ? "我的问题" : "My question") : question.parentName(chinese: chinese))
                Spacer(minLength: 6)
                if let date = question.createdDate { Text(date, style: .date) }
            }
            .font(.footnote)
            .foregroundStyle(AlphaBottleStyle.secondary)
            Group {
                if expanded {
                    Text(question.body).textSelection(.enabled)
                } else {
                    Text(question.body)
                }
            }
                .font(.title3.weight(.medium))
                .padding(expanded ? 14 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(expanded ? Color.white.opacity(0.45) : Color.clear, in: RoundedRectangle(cornerRadius: 18))
            if !expanded {
                Label {
                    Text(chinese ? "\(question.replyCount) 条回复" : "\(question.replyCount) \(question.replyCount == 1 ? "reply" : "replies")")
                } icon: { AlphaBottleIcon() }
                .font(.footnote)
                .foregroundStyle(AlphaBottleStyle.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .modifier(AlphaBottleCard())
        .contentShape(Rectangle())
    }
}

private struct AlphaBottleAuthorLine: View {
    let parent: AlphaBottleParent?
    let anonymized: Bool
    let myLabel: String?
    let chinese: Bool
    let origin: URL

    var body: some View {
        HStack(spacing: 9) {
            AsyncImage(url: portraitURL) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Color(red: 0.94, green: 0.86, blue: 0.87)
                        .overlay(alignment: .topLeading) {
                            Image("AlphaChatAvatar").resizable()
                                .frame(width: 84.24, height: 112.66).offset(x: -12.42, y: -3.43)
                        }
                }
            }
            .frame(width: 36, height: 36).clipShape(Circle()).accessibilityHidden(true)
            Text(myLabel ?? (anonymized ? nil : parent?.displayName) ?? (chinese ? "匿名家长" : "Anonymous parent"))
            if !anonymized && parent?.isVirtualParent == true {
                Text(chinese ? "· AI 家长" : "· AI parent")
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(AlphaBottleStyle.secondary)
    }

    private var portraitURL: URL? {
        guard !anonymized, let path = parent?.avatar?.generatedURL,
              path.hasPrefix("/api/community/v1/generated-avatars/"),
              let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              url.scheme == "https", url.host == origin.host else { return nil }
        return url
    }
}

private struct AlphaBottleIcon: View {
    var body: some View {
        Image("AlphaCommunityBottle")
            .resizable().scaledToFit().frame(width: 8, height: 16)
            .rotationEffect(.degrees(45)).frame(width: 23, height: 20)
            .accessibilityHidden(true)
    }
}

private struct AlphaBottleBackdrop: View {
    var hub = false

    var body: some View {
        GeometryReader { proxy in
            Image(hub ? "AlphaCommunityHub" : "AlphaCommunityBeach")
                .resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private struct AlphaBottleCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
            .background(Color(red: 1, green: 0.98, blue: 0.95).opacity(0.77), in: RoundedRectangle(cornerRadius: 28))
            .shadow(color: AlphaBottleStyle.ink.opacity(0.12), radius: 8, y: 2)
    }
}

private enum AlphaBottleStyle {
    static let ink = Color(red: 0.29, green: 0.27, blue: 0.30)
    static let secondary = Color(red: 0.44, green: 0.42, blue: 0.45)
    static let purple = Color(red: 0.45, green: 0.36, blue: 0.52)
    static let coral = Color(red: 0.92, green: 0.51, blue: 0.51)
}

private enum AlphaBottlePreview<Item> {
    case loading, loaded(Item?), failed
}

private struct AlphaBottlePage<Item: Decodable>: Decodable {
    let items: [Item]
    let nextCursor: String?
    let question: AlphaBottleQuestion?
    let allThread: AlphaBottleThread?
    let threadID: String?
    let canPost: Bool?

    enum CodingKeys: String, CodingKey {
        case items, question
        case nextCursor = "next_cursor"
        case allThread = "all_thread"
        case threadID = "thread_id"
        case canPost = "can_post"
    }
}

private struct AlphaBottleParent: Decodable {
    struct Avatar: Decodable {
        let generatedURL: String?
        enum CodingKeys: String, CodingKey { case generatedURL = "generated_url" }
    }
    let displayName: String?
    let avatar: Avatar?
    let anonymous: Bool?
    let isVirtualParent: Bool?

    enum CodingKeys: String, CodingKey {
        case avatar, anonymous
        case displayName = "display_name"
        case isVirtualParent = "is_virtual_parent"
    }
}

private struct AlphaBottleQuestion: Decodable, Identifiable {
    let id: String
    let body: String
    let status: String?
    let replyCount: Int
    let author: AlphaBottleParent?
    let isMine: Bool
    let anonymous: Bool
    let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case body, author, anonymous, status
        case id = "question_id"
        case replyCount = "reply_count"
        case isMine = "is_mine"
        case createdAt = "created_at"
    }

    var createdDate: Date? {
        guard let createdAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: createdAt) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: createdAt)
    }

    func parentName(chinese: Bool) -> String {
        (anonymous ? nil : author?.displayName) ?? (chinese ? "匿名家长" : "Anonymous parent")
    }
}

private struct AlphaBottleDelivery: Decodable, Identifiable {
    let id: String
    let question: AlphaBottleQuestion
    let state: String?
    let version: Int?

    var isWaiting: Bool { (state == nil || state == "waiting") && UUID(uuidString: id) != nil }

    enum CodingKeys: String, CodingKey {
        case question, state, version
        case id = "delivery_id"
    }
}

private struct AlphaBottleReply: Decodable, Identifiable {
    let id: String
    let threadID: String
    let body: String
    let author: AlphaBottleParent?
    let isMine: Bool
    let anonymous: Bool
    let commentCount: Int
    let allowedActions: [String]?
    var canComment: Bool { allowedActions?.contains("comment") == true }

    enum CodingKeys: String, CodingKey {
        case body, author, anonymous
        case id = "reply_id"
        case threadID = "thread_id"
        case isMine = "is_mine"
        case commentCount = "comment_count"
        case allowedActions = "allowed_actions"
    }
}

private struct AlphaBottleComment: Decodable, Identifiable {
    let id: String
    let body: String
    let author: AlphaBottleParent?
    let isMine: Bool

    enum CodingKeys: String, CodingKey {
        case body, author
        case id = "comment_id"
        case isMine = "is_mine"
    }
}

private struct AlphaBottleThread: Decodable {
    let id: String
    let commentCount: Int
    let canPost: Bool?

    enum CodingKeys: String, CodingKey {
        case id = "thread_id"
        case commentCount = "comment_count"
        case canPost = "can_post"
    }
}

private struct AlphaBottlePostTarget: Hashable {
    let questionID: String
    let threadID: String

    init?(questionID: String, threadID: String) {
        guard UUID(uuidString: questionID) != nil,
              threadID == "all" || UUID(uuidString: threadID) != nil else { return nil }
        self.questionID = questionID
        self.threadID = threadID
    }

    var path: String { "/community/v1/questions/\(questionID)/reply-threads/\(threadID)/comments" }
}

private extension AlphaBottlePage where Item == AlphaBottleReply {
    func postTarget(forQuestion id: String) -> AlphaBottlePostTarget? {
        guard let question, question.id == id, question.status == "open" else { return nil }
        if question.isMine {
            guard allThread?.id == "all", allThread?.canPost == true else { return nil }
            return AlphaBottlePostTarget(questionID: id, threadID: "all")
        }
        // Responders can read the public thread but can only write to their own.
        guard let reply = items.first(where: { $0.isMine && $0.canComment }),
              reply.id == reply.threadID else { return nil }
        return AlphaBottlePostTarget(questionID: id, threadID: reply.threadID)
    }
}

private extension AlphaBottlePage where Item == AlphaBottleComment {
    func postTarget(forQuestion id: String, thread: String) -> AlphaBottlePostTarget? {
        guard canPost == true, threadID == thread else { return nil }
        return AlphaBottlePostTarget(questionID: id, threadID: thread)
    }
}

private struct AlphaBottleCommentRequest: Encodable {
    let body: String
    let language: String
    let client_message_id = UUID().uuidString.lowercased()
}

@MainActor
private struct AlphaBottleCommentComposer: View {
    let target: AlphaBottlePostTarget
    let service: AlphaBottleService
    let onSent: (String) async -> Void
    @State private var draft = ""
    @State private var pending: AlphaBottleCommentRequest?
    @State private var sending = false
    @State private var sent = false
    @State private var error: String?
    @FocusState private var focused: Bool
    private var copy: AlphaFriendCopy { AlphaFriendCopy(language: service.language) }
    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: Bool { text.unicodeScalars.count > 1_000 }
    private var canSend: Bool { !sending && !text.isEmpty && !tooLong }
    private var label: String {
        target.threadID == "all" ? copy("回复所有人", "Reply to everyone") : copy("你的回复", "Your reply")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.footnote).foregroundStyle(AlphaBottleStyle.secondary)
                Spacer(minLength: 4)
                if sent && draft.isEmpty {
                    Label(copy("已发送", "Sent"), systemImage: "checkmark")
                        .font(.footnote).foregroundStyle(AlphaBottleStyle.purple)
                }
                if focused {
                    Button(copy("完成", "Done")) { focused = false }
                        .font(.subheadline).frame(minWidth: 44, minHeight: 36)
                        .foregroundStyle(AlphaBottleStyle.purple)
                }
            }
            HStack(alignment: .bottom, spacing: 6) {
                editor
                    .font(.body)
                    .focused($focused)
                    .frame(height: focused || !draft.isEmpty ? 80 : 44)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(copy("写下你的回复…", "Write your reply…"))
                                .font(.body).foregroundStyle(AlphaBottleStyle.secondary.opacity(0.8))
                                .lineLimit(1).padding(.top, 8).padding(.leading, 5)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel(label)
                    .accessibilityIdentifier("alpha-community-comment-input")
                    .disabled(sending)
                Button { Task { await send() } } label: {
                    Group {
                        if sending { ProgressView().tint(.white) }
                        else { Text(copy("发送", "Send")).font(.subheadline.weight(.medium)).foregroundStyle(.white) }
                    }
                    .frame(minWidth: 54, minHeight: 32)
                    .background(AlphaBottleStyle.coral.opacity(canSend || sending ? 1 : 0.55), in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityIdentifier("alpha-community-comment-send")
            }
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(Color.white.opacity(0.72), in: RoundedRectangle(cornerRadius: 18))
            if tooLong {
                Text(copy("回复不能超过 1000 个字", "Limit your reply to 1,000 characters.")).font(.footnote)
            } else if let error {
                Text(error).font(.footnote)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .modifier(AlphaBottleCard())
        .padding(.horizontal, 12).padding(.vertical, 10)
        .onChange(of: draft) { value in
            if !value.isEmpty { sent = false }
            if pending?.body != text { pending = nil; error = nil }
        }
    }

    @ViewBuilder private var editor: some View {
        if #available(iOS 16, *) {
            TextEditor(text: $draft).scrollContentBackground(.hidden)
        } else {
            TextEditor(text: $draft).blendMode(.multiply)
        }
    }

    private func send() async {
        guard canSend else { return }
        let request = pending ?? AlphaBottleCommentRequest(body: text, language: service.translationLanguage)
        pending = request
        sending = true
        error = nil
        defer { sending = false }
        do {
            let id = try await service.postComment(request, to: target)
            pending = nil
            if text == request.body { draft = "" }
            focused = false
            sent = true
            await onSent(id)
        } catch AlphaAPIError.http(_, "QUESTION_CLOSED") {
            error = copy("此问题已关闭", "This question is closed.")
        } catch {
            self.error = service.message(for: error)
        }
    }
}

@MainActor
private struct AlphaBottleService {
    let token: String
    let onUnauthorized: () -> Void
    var language = "en"
    var aiAllowed: () -> Bool = { false }
    private let api = AlphaAPI()
    var origin: URL { AlphaAPI.baseURL.deletingLastPathComponent() }
    var translationLanguage: String { AlphaFriendCopy(language: language).serverLanguage }

    func page<Item: Decodable>(
        _ route: String, query: [String: String], cursor: String?, limit: Int = 50
    ) async throws -> AlphaBottlePage<Item> {
        var parameters = query.filter { !$0.value.isEmpty }
        parameters["page_size"] = String(limit)
        parameters["cursor"] = cursor
        var parts = URLComponents()
        parts.path = "/community/v1" + route
        parts.queryItems = parameters.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let encoded = parts.string else { throw AlphaAPIError.invalidRequest }
        // Starlette follows the URL form-encoding rule, where a literal plus
        // is a space unless percent-encoded.
        return try await api.get(encoded.replacingOccurrences(of: "+", with: "%2B"), token: token)
    }

    func preview<Item: Decodable>(_ route: String, query: [String: String] = [:], type: Item.Type) async -> AlphaBottlePreview<Item> {
        do {
            let result: AlphaBottlePage<Item> = try await page(route, query: query, cursor: nil, limit: 1)
            return .loaded(result.items.first)
        } catch {
            if !Task.isCancelled { _ = message(for: error) }
            return .failed
        }
    }

    func postComment(_ request: AlphaBottleCommentRequest, to target: AlphaBottlePostTarget) async throws -> String {
        struct Result: Decodable { let comment: AlphaBottleComment }
        let result: Result = try await api.send(target.path, token: token, body: request)
        guard result.comment.isMine, UUID(uuidString: result.comment.id) != nil else {
            throw AlphaAPIError.invalidResponse
        }
        return result.comment.id
    }

    func autoTranslateMessages() async throws -> Bool {
        let prefs: TranslationPreferences = try await api.get("/community/v1/preferences", token: token)
        return prefs.autoTranslate
    }

    func translateReplies(_ ids: [String], scope: AlphaBottleTranslationScope) async throws -> TranslationBatch {
        let body = TranslationRequest(target_language: scope.language, item_ids: ids, thread_id: scope.threadID)
        let result: TranslationBatch = try await api.send(
            "/community/v1/questions/\(scope.questionID)/reply-translations", token: token, body: body
        )
        guard result.targetLanguage == scope.language else { throw AlphaAPIError.invalidResponse }
        return result
    }

    private struct TranslationPreferences: Decodable {
        let autoTranslate: Bool
        enum CodingKeys: String, CodingKey { case autoTranslate = "auto_translate_messages" }
    }

    private struct TranslationRequest: Encodable {
        let target_language: String
        let item_ids: [String]
        let thread_id: String?
        let ai_consent_version = AlphaAPI.aiConsentVersion
    }

    struct TranslationBatch: Decodable {
        let targetLanguage: String
        let translations: [String: String]
        let retryableIDs: [String]?
        enum CodingKeys: String, CodingKey {
            case translations
            case targetLanguage = "target_language"
            case retryableIDs = "retryable_item_ids"
        }

        func result(for item: AlphaBottleTranslationItem) -> AlphaBottleTranslationResult {
            if retryableIDs?.contains(item.id) == true { return .failed }
            // An omitted ID without a retry flag means no translation is needed.
            guard let raw = translations[item.id] else { return .original }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return .failed }
            return text == item.original.trimmingCharacters(in: .whitespacesAndNewlines) ? .original : .translated(text)
        }
    }

    func message(for error: Error) -> String {
        if let failure = error as? AlphaAPIError {
            if case .unauthorized = failure { onUnauthorized() }
            return failure.localizedDescription
        }
        return AlphaLanguage.text("暂时无法读取漂流瓶，请稍后重试。", "Could not load this bottle. Please try again.")
    }
}


/// The notification route resolves ownership with the server before creating
/// this view. The target is read again before navigation, and a read receipt
/// is sent only after the requested content was loaded and rendered.
@MainActor
struct AlphaCommunityPushThread: View {
    let questionID: String
    let threadID: String?
    let replyID: String?
    let commentID: String?
    let notificationID: String
    let token: String
    let chinese: Bool
    let language: String
    let aiAllowed: () -> Bool
    let onUnauthorized: () -> Void

    @State private var question: AlphaBottleQuestion?
    @State private var error: String?
    @State private var acknowledged = false

    var body: some View {
        Group {
            if let question {
                let service = AlphaBottleService(token: token, onUnauthorized: onUnauthorized,
                                                 language: language, aiAllowed: aiAllowed)
                if let threadID {
                    AlphaBottleComments(questionID: question.id, threadID: threadID, chinese: chinese, service: service,
                                       focusCommentID: commentID, onTargetAppear: markAsRead)
                } else {
                    AlphaBottleReplies(question: question, chinese: chinese, service: service,
                                       focusReplyID: replyID, onTargetAppear: markAsRead)
                }
            } else if let error {
                VStack(spacing: 14) {
                    Text(error).multilineTextAlignment(.center)
                    Button(chinese ? "重试" : "Try again") { Task { await load() } }
                }
                .padding(24)
            } else {
                ProgressView()
            }
        }
        .task(id: questionID) { await load() }
    }

    private func load() async {
        guard UUID(uuidString: questionID) != nil, UUID(uuidString: notificationID) != nil,
              threadID == nil || threadID == "all" || threadID.flatMap(UUID.init(uuidString:)) != nil,
              commentID == nil || threadID != nil && commentID.flatMap(UUID.init(uuidString:)) != nil,
              replyID == nil || threadID == nil && replyID.flatMap(UUID.init(uuidString:)) != nil
        else {
            error = chinese ? "当前通知无法打开。" : "This notification cannot be opened."
            return
        }
        error = nil
        do {
            let result: QuestionEnvelope = try await AlphaAPI().get("/community/v1/questions/\(questionID)", token: token)
            try Task.checkCancellation()
            guard result.question.id == questionID else { throw AlphaAPIError.invalidResponse }
            question = result.question
        } catch is CancellationError {
        } catch {
            self.error = AlphaBottleService(token: token, onUnauthorized: onUnauthorized).message(for: error)
        }
    }

    private func markAsRead() async {
        guard !acknowledged, !Task.isCancelled else { return }
        do {
            let receipt: ReadReceipt = try await AlphaAPI().send(
                "/community/v1/me/notifications/\(notificationID)/read", token: token, body: EmptyBody()
            )
            acknowledged = receipt.notificationID.lowercased() == notificationID && receipt.readAt != nil
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch {}
    }

    private struct QuestionEnvelope: Decodable { let question: AlphaBottleQuestion }
    private struct EmptyBody: Encodable {}
    private struct ReadReceipt: Decodable {
        let notificationID: String
        let readAt: String?
        enum CodingKeys: String, CodingKey { case notificationID = "notification_id", readAt = "read_at" }
    }
}
