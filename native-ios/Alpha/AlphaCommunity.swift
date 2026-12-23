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
    @State private var showingMine = false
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
                onUnauthorized: service.onUnauthorized,
                openMyQuestions: { showingMine = true }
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
                NavigationLink(isActive: $showingMine) {
                    AlphaMyBottles(chinese: chinese, service: service) { await loadPreviews() }
                        .navigationBarHidden(false)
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
        if question.status == "closed" { return t("已关闭", "Closed") }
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

private struct AlphaBottleBatch: Encodable {
    enum Action: String, Codable { case close, delete }
    struct Item: Encodable, Equatable {
        let question_id: String
        let expected_version: Int?
    }
    struct Receipt: Decodable {
        struct Entry: Decodable {
            let question_id: String
            let ok: Bool
            let status: String?
            let version: Int?
        }
        let action: Action
        let results: [Entry]
        let all_succeeded: Bool
    }

    let action: Action
    let items: [Item]
    let confirmed = true
    let client_request_id = UUID().uuidString.lowercased()

    init?(action: Action, questions: [AlphaBottleQuestion], selection: Set<String>) {
        let chosen = questions.filter { selection.contains($0.id) }
        guard (1...50).contains(selection.count), chosen.count == selection.count,
              Set(chosen.map(\.id)) == selection, chosen.allSatisfy({ $0.permits(action) }) else { return nil }
        self.action = action
        items = chosen.map { Item(question_id: $0.id, expected_version: $0.version) }
    }

    // A 200 can contain both successes and failures. Never apply an unconfirmed result.
    func acceptedVersions(_ receipt: Receipt) throws -> [String: Int] {
        guard receipt.action == action, receipt.results.count == items.count,
              Set(receipt.results.map(\.question_id)) == Set(items.map(\.question_id)),
              receipt.all_succeeded == receipt.results.allSatisfy(\.ok) else { throw AlphaAPIError.invalidResponse }
        var accepted: [String: Int] = [:]
        for row in receipt.results where row.ok {
            guard row.status == (action == .close ? "closed" : "deleted"),
                  let version = row.version, version >= 1 else { throw AlphaAPIError.invalidResponse }
            accepted[row.question_id] = version
        }
        return accepted
    }
}

@MainActor
private struct AlphaMyBottles: View {
    let chinese: Bool
    let service: AlphaBottleService
    let onChange: () async -> Void
    @State private var search = ""
    @State private var questions: [AlphaBottleQuestion] = []
    @State private var cursor: String?
    @State private var loading = true
    @State private var revision = UUID()
    @State private var loadError: String?
    @State private var failedCursor: String?
    @FocusState private var searching: Bool
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var asking: AlphaBottleBatch?
    @State private var unconfirmed: AlphaBottleBatch?
    @State private var saving = false
    @State private var notice: String?
    private var copy: AlphaFriendCopy { .init(language: service.language) }
    private var term: String {
        String(search.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix(100))
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                searchBar
                if !selecting, !questions.isEmpty {
                    Text(copy("\(questions.count) 个漂流瓶", "\(questions.count) \(questions.count == 1 ? "bottle" : "bottles")")
                         + (cursor == nil ? "" : "+"))
                        .font(.footnote).foregroundStyle(AlphaBottleStyle.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 24).padding(.top, 12)
                }
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(AlphaBottleStyle.purple)
                        .multilineTextAlignment(.center).padding(10)
                        .accessibilityIdentifier("alpha-bottle-transition-result")
                }
                list
                if selecting { footer }
            }
            .disabled(saving || asking != nil)
            .accessibilityHidden(asking != nil)
            if let asking { confirmation(asking) }
        }
        .background { AlphaBottleBackdrop() }
        .navigationTitle(copy("我的问题", "My questions"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(asking != nil || saving)
        .task(id: term) {
            let current = term
            questions = []
            cursor = nil
            unconfirmed = nil
            selected = []
            selecting = false
            asking = nil
            notice = nil
            loadError = nil
            loading = true
            revision = UUID()
            if !current.isEmpty { try? await Task.sleep(nanoseconds: 300_000_000) }
            guard !Task.isCancelled, term == current else { return }
            await load()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(AlphaBottleStyle.secondary).accessibilityHidden(true)
                TextField(copy("搜索", "Search"), text: $search)
                    .focused($searching).submitLabel(.search)
                    .onSubmit { searching = false }
                    .textFieldStyle(.plain).frame(minHeight: 44)
                    .accessibilityIdentifier("alpha0-community-question-search")
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(AlphaBottleStyle.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(copy("清除搜索", "Clear search"))
                    .accessibilityIdentifier("alpha0-community-question-search-clear")
                }
            }
            .padding(.leading, 16).padding(.trailing, 4)
            .background(.white.opacity(0.8), in: Capsule())
            Button {
                searching = false
                selected = []
                notice = nil
                selecting.toggle()
            } label: {
                if selecting {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                        .background(.white.opacity(0.8), in: Circle())
                        .accessibilityLabel(copy("退出选择", "Exit selection"))
                } else {
                    Text(copy("选择", "Select")).font(.subheadline)
                        .padding(.horizontal, 12).frame(minHeight: 28)
                        .background(.white.opacity(0.8), in: Capsule()).frame(minHeight: 44)
                }
            }
            .buttonStyle(.plain).foregroundStyle(AlphaBottleStyle.secondary)
            .disabled(!selecting && questions.isEmpty)
            .accessibilityIdentifier(selecting ? "final-exit-selection" : "final-select-questions")
        }
        .padding(.horizontal, 12).padding(.top, 12)
    }

    private var list: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(spacing: 16) {
                ForEach(questions) { question in
                    if selecting {
                        Button { toggle(question.id) } label: {
                            card(question)
                                .overlay(alignment: .topTrailing) {
                                    Image(systemName: selected.contains(question.id) ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 20)).foregroundStyle(AlphaBottleStyle.purple)
                                        .padding(12).accessibilityHidden(true)
                                }
                        }
                        .accessibilityAddTraits(selected.contains(question.id) ? .isSelected : [])
                        .disabled(!question.permits(.delete) && !question.permits(.close))
                    } else {
                        NavigationLink { AlphaBottleReplies(question: question, chinese: chinese, service: service) }
                            label: { card(question) }
                    }
                }
                if loading { ProgressView().padding(18) }
                else if let loadError {
                    Text(loadError).font(.footnote)
                    Button(copy("点此重试", "Retry")) { Task { await load(after: failedCursor) } }.frame(minHeight: 44)
                } else if let cursor {
                    Button(copy("查看更多", "Load more")) { Task { await load(after: cursor) } }.frame(minHeight: 44)
                } else if questions.isEmpty {
                    Text(term.isEmpty ? copy("还没有发出漂流瓶", "No bottles sent yet") : copy("没有匹配的问题", "No matching questions"))
                        .font(.subheadline).foregroundStyle(AlphaBottleStyle.secondary).padding(20)
                }
            }
            .buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 24)
        }
        .accessibilityIdentifier("final-my-questions-scroll")
        .refreshable { await load() }
    }

    private func card(_ question: AlphaBottleQuestion) -> some View {
        AlphaBottleQuestionCard(question: question, chinese: chinese, language: service.language, selecting: selecting)
            .opacity(question.status == "closed" ? 0.74 : 1)
    }

    private func toggle(_ id: String) {
        notice = nil
        if selected.remove(id) == nil {
            if selected.count < 50 { selected.insert(id) }
            else { notice = copy("一次最多选择 50 个漂流瓶。", "Select up to 50 bottles at a time.") }
        }
    }

    private func batch(_ action: AlphaBottleBatch.Action) -> AlphaBottleBatch? {
        guard let fresh = AlphaBottleBatch(action: action, questions: questions, selection: selected) else { return nil }
        if let unconfirmed, unconfirmed.action == action, unconfirmed.items == fresh.items { return unconfirmed }
        return fresh
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if saving { ProgressView() }
            Text(copy("已选择 \(selected.count) 个漂流瓶", "\(selected.count) selected")).font(.footnote)
                .foregroundStyle(AlphaBottleStyle.secondary)
            HStack {
                AlphaFriendsButton(copy("关闭漂流瓶", "Close bottles"), secondary: true) {
                    searching = false
                    asking = batch(.close)
                }
                .disabled(loading || batch(.close) == nil)
                .accessibilityIdentifier("final-question-close")
                AlphaFriendsButton(copy("删除漂流瓶", "Delete bottles")) {
                    searching = false
                    asking = batch(.delete)
                }
                .disabled(loading || batch(.delete) == nil)
                .accessibilityIdentifier("final-question-delete")
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 8)
        .accessibilityIdentifier("final-question-selection-footer")
    }

    private func confirmation(_ batch: AlphaBottleBatch) -> some View {
        let closing = batch.action == .close
        let count = batch.items.count
        return ZStack {
            Color.white.opacity(0.5).background(.ultraThinMaterial).ignoresSafeArea()
            VStack(spacing: 16) {
                Text(closing ? copy("确定关闭这 \(count) 个漂流瓶？", "Close \(count) selected?")
                             : copy("确定删除这 \(count) 个漂流瓶？", "Delete \(count) selected?"))
                    .font(.system(size: 20, weight: .medium))
                Text(closing ? copy("关闭后不能再收到新的回复。", "Closed bottles receive no new replies.")
                             : copy("删除后，你和收到问题的家长都看不到它。", "Deleted bottles disappear for you and the parents who received them."))
                    .font(.subheadline)
                HStack {
                    AlphaFriendsButton(copy("取消", "Cancel"), secondary: true) { asking = nil }
                    AlphaFriendsButton(closing ? copy("确定关闭", "Close") : copy("确定删除", "Delete")) {
                        guard !saving, asking?.client_request_id == batch.client_request_id else { return }
                        asking = nil
                        saving = true
                        Task { await submit(batch) }
                    }
                    .accessibilityIdentifier("final-confirm-questions")
                }
            }
            .padding(24).frame(maxWidth: 354)
            .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 28))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
            .padding(.horizontal, 12)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { asking = nil }
    }

    private func load(after cursor: String? = nil) async {
        guard !saving, asking == nil, cursor == nil || !loading else { return }
        let request = UUID()
        revision = request
        let scope = term
        loading = true
        loadError = nil
        defer { if request == revision { loading = false } }
        do {
            let page: AlphaBottlePage<AlphaBottleQuestion> = try await service.page(
                "/me/questions", query: ["q": scope, "status": "all"], cursor: cursor
            )
            guard !Task.isCancelled, revision == request, term == scope else { return }
            var rows = cursor == nil ? [] : questions
            var seen = Set(rows.map(\.id))
            for row in page.items where row.isMine && seen.insert(row.id).inserted { rows.append(row) }
            questions = rows.sorted { a, b in
                if (a.status == "open") != (b.status == "open") { return a.status == "open" }
                return (a.createdAt ?? "") > (b.createdAt ?? "")
            }
            selected.formIntersection(seen)
            self.cursor = page.nextCursor
        } catch {
            guard !Task.isCancelled, revision == request, term == scope else { return }
            failedCursor = cursor
            loadError = service.message(for: error)
        }
    }

    private func submit(_ batch: AlphaBottleBatch) async {
        defer { saving = false }
        do {
            let versions = try await service.transition(batch)
            guard !Task.isCancelled else { return }
            unconfirmed = nil
            selected.subtract(versions.keys)
            if batch.action == .delete {
                questions.removeAll { versions[$0.id] != nil }
            } else {
                for index in questions.indices {
                    if let version = versions[questions[index].id] {
                        questions[index].status = "closed"
                        questions[index].version = version
                        questions[index].allowedActions?.removeAll { $0 != "delete" }
                    }
                }
                questions.sort { $0.status == "open" && $1.status != "open" }
            }
            selecting = !selected.isEmpty
            notice = selecting
                ? copy("有 \(selected.count) 个漂流瓶未处理，已保留选择。请刷新后重试。",
                       "\(selected.count) could not be updated and remain selected. Refresh and retry.")
                : (batch.action == .close ? copy("已关闭", "Closed") : copy("已删除", "Deleted"))
            if !versions.isEmpty { await onChange() }
        } catch {
            guard !Task.isCancelled else { return }
            unconfirmed = batch
            if let failure = error as? AlphaAPIError, case .unauthorized = failure {
                service.onUnauthorized()
            } else {
                notice = copy("暂时无法确认结果，请下拉刷新后再试。", "Couldn’t confirm the result. Pull down to refresh before retrying.")
            }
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
                NavigationLink {
                    AlphaBottleReplies(question: delivery.question, chinese: chinese, service: service,
                                       delivery: tab == .waiting ? delivery.receipt : nil,
                                       onAnswered: {
                                           tab = .replied
                                           await onAnswered()
                                       })
                } label: {
                    AlphaBottleQuestionCard(question: delivery.question, chinese: chinese, language: language)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("alpha0-community-answer-\(delivery.id)")
            }
        }
        .background { AlphaBottleBackdrop() }
        .navigationTitle(chinese ? "收到问题" : "Received questions")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AlphaBottleReplies: View {
    let question: AlphaBottleQuestion
    let chinese: Bool
    let service: AlphaBottleService
    var delivery: AlphaBottleReceipt?
    var onAnswered: (() async -> Void)?
    var focusReplyID: String?
    var onTargetAppear: (() async -> Void)?
    @State private var answered = false
    @State private var composing = false

    private var receipt: AlphaBottleReceipt? { delivery ?? question.delivery }
    private var awaitingAnswer: Bool { !answered && receipt?.allowsAnswer(to: question) == true }

    @ViewBuilder
    private func questionHeader(_ current: AlphaBottleQuestion) -> some View {
        let copy = AlphaFriendCopy(language: service.language)
        AlphaBottleQuestionCard(question: current, chinese: chinese, language: service.language,
                                expanded: true, reportService: service)
        if awaitingAnswer, current.id == question.id, let receipt, receipt.allowsAnswer(to: current) {
            HStack(spacing: 12) {
                Image("AlphaChatAvatar").resizable().scaledToFill()
                    .frame(width: 40, height: 40).clipShape(Circle()).accessibilityHidden(true)
                Button { composing = true } label: {
                    Text(copy("你有想法吗？", "Would you like to share?"))
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(.white)
                        .padding(.horizontal, 24).frame(minHeight: 44)
                        .background(Color(red: 193/255, green: 160/255, blue: 221/255), in: Capsule())
                        .shadow(color: AlphaBottleStyle.purple.opacity(0.18), radius: 8, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("final-share-experience")
                Spacer(minLength: 0)
            }
            .sheet(isPresented: $composing) {
                AlphaCommunityCompose(
                    target: .response(deliveryID: receipt.id, question: current.body, expectedVersion: receipt.version),
                    token: service.token, language: service.language, canShareQuestion: service.aiAllowed,
                    onUnauthorized: service.onUnauthorized
                ) { _ in
                    composing = false
                    answered = true
                    Task { await onAnswered?() }
                }
            }
        }
    }

    var body: some View {
        AlphaBottleList(chinese: chinese, service: service, route: "/questions/\(question.id)/replies", query: [:],
                        empty: awaitingAnswer ? "" : (chinese ? "还没有家长回复" : "No replies yet"),
                        focusID: focusReplyID, onTargetAppear: onTargetAppear,
                        replyTarget: { $0.postTarget(forQuestion: question.id) },
                        translation: .init(questionID: question.id, original: { $0.body })) { (page: AlphaBottlePage<AlphaBottleReply>?) in
            questionHeader(page?.question ?? question)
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
                HStack {
                    AlphaBottleAuthorLine(parent: reply.author, anonymized: reply.anonymous,
                                          myLabel: reply.isMine ? (chinese ? "我的回复" : "My reply") : nil,
                                          chinese: chinese, origin: service.origin)
                    Spacer(minLength: 4)
                    AlphaBottleReportButton(service: service, kind: "reply", id: reply.id, mine: reply.isMine,
                                            mayBlock: !reply.anonymous && reply.author?.anonymous == false)
                }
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
        .id(answered)
        .navigationTitle(awaitingAnswer ? AlphaFriendCopy(language: service.language)("收到问题", "Received question")
                         : AlphaFriendCopy(language: service.language)("漂流瓶回复", "Bottle replies"))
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
                HStack {
                    AlphaBottleAuthorLine(parent: comment.author, anonymized: comment.author?.anonymous == true,
                                          myLabel: comment.isMine ? (chinese ? "你的回复" : "Your reply") : nil,
                                          chinese: chinese, origin: service.origin)
                    Spacer(minLength: 4)
                    AlphaBottleReportButton(service: service, kind: "comment", id: comment.id, mine: comment.isMine,
                                            mayBlock: comment.author?.anonymous == false)
                }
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
            if !empty.isEmpty && latestPage != nil && items.isEmpty && cursor == nil && error == nil {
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

private struct AlphaBottleReportButton: View {
    let service: AlphaBottleService
    let kind: String
    let id: String
    let mine: Bool
    let mayBlock: Bool
    @State private var showing = false
    @State private var submitted = false

    var body: some View {
        if !mine, UUID(uuidString: id) != nil {
            let copy = AlphaFriendCopy(language: service.language)
            Button { showing = true } label: {
                Text(submitted ? copy("已举报", "Reported") : copy("举报", "Report"))
                    .font(.footnote).foregroundStyle(AlphaBottleStyle.purple)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(submitted)
            .buttonStyle(.plain)
            .accessibilityIdentifier("final-report-\(kind)-\(id)")
            .sheet(isPresented: $showing) {
                AlphaFriendReport(service: AlphaFriendsService(token: service.token, onUnauthorized: service.onUnauthorized),
                                  copy: copy, kind: kind, id: id, mayBlock: mayBlock) {
                    submitted = true
                }
            }
        }
    }
}

private struct AlphaBottleQuestionCard: View {
    let question: AlphaBottleQuestion
    let chinese: Bool
    var language: String? = nil
    var expanded = false
    var reportService: AlphaBottleService?
    var selecting = false
    private var copy: AlphaFriendCopy { .init(language: language ?? (chinese ? "zh-CN" : "en")) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if !question.isMine, !question.anonymous, question.author?.isVirtualParent == true {
                    Text(question.parentName(chinese: chinese) + copy(" · AI 家长", " · AI parent"))
                } else {
                    Text(question.isMine ? (question.anonymous ? copy("匿名提问", "Asked anonymously") : copy("我的问题", "My question"))
                         : question.parentName(chinese: chinese))
                }
                Spacer(minLength: 6)
                if let date = question.createdDate { Text(date, style: .date) }
                if let reportService {
                    AlphaBottleReportButton(service: reportService, kind: "question", id: question.id,
                                            mine: question.isMine, mayBlock: !question.anonymous && question.author?.anonymous == false)
                }
            }
            .padding(.trailing, selecting ? 24 : 0)
            .font(.footnote)
            .foregroundStyle(AlphaBottleStyle.secondary)
            if !question.isMine, let age = question.ageLabel(copy) {
                Text(age).font(.footnote).foregroundStyle(AlphaBottleStyle.secondary)
                    .accessibilityIdentifier("alpha-community-authorized-age")
            }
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
            if question.status == "closed" {
                Text(expanded ? copy("此问题已关闭，不能继续回复。", "This question is closed. Replies are disabled.")
                              : copy("已关闭", "Closed"))
                    .font(.footnote).foregroundStyle(AlphaBottleStyle.secondary)
            } else if !expanded {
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
    var status: String?
    var version: Int?
    var allowedActions: [String]?
    let replyCount: Int
    let author: AlphaBottleParent?
    let isMine: Bool
    let anonymous: Bool
    let createdAt: String?
    let showChildAge: Bool?
    let childAgeMonths: Int?
    let delivery: AlphaBottleReceipt?

    enum CodingKeys: String, CodingKey {
        case body, author, anonymous, status, delivery, version
        case allowedActions = "allowed_actions"
        case showChildAge = "show_child_age"
        case childAgeMonths = "child_age_months"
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

    func permits(_ action: AlphaBottleBatch.Action) -> Bool {
        guard isMine, UUID(uuidString: id) != nil, status == "open" || status == "closed",
              allowedActions?.contains(action.rawValue) != false else { return false }
        return action == .delete || status == "open"
    }

    func ageLabel(_ copy: AlphaFriendCopy) -> String? {
        // Only the disclosure on this question authorizes displaying its age.
        guard showChildAge == true, let months = childAgeMonths, months >= 0 else { return nil }
        let years = months / 12, rest = months % 12
        let cn = (years > 0 ? "\(years)岁" : "") + (rest > 0 || years == 0 ? "\(rest)个月" : "")
        let en = years == 0 ? "\(rest) mo" : "\(years) \(years == 1 ? "yr" : "yrs")" + (rest > 0 ? " \(rest) mo" : "")
        return copy("孩子年龄：\(cn)", "Child’s age: \(en)")
    }

    func parentName(chinese: Bool) -> String {
        (anonymous ? nil : author?.displayName) ?? (chinese ? "匿名家长" : "Anonymous parent")
    }
}

private struct AlphaBottleReceipt: Decodable {
    let id: String
    let state: String?
    let version: Int?

    enum CodingKeys: String, CodingKey {
        case id = "delivery_id"
        case state, version
    }

    func allowsAnswer(to question: AlphaBottleQuestion) -> Bool {
        state == "waiting" && !question.isMine && question.status == "open" &&
        UUID(uuidString: id) != nil && UUID(uuidString: question.id) != nil
    }
}

private struct AlphaBottleDelivery: Decodable, Identifiable {
    let id: String
    let question: AlphaBottleQuestion
    let state: String?
    let version: Int?

    var receipt: AlphaBottleReceipt { .init(id: id, state: state, version: version) }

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

    func transition(_ batch: AlphaBottleBatch) async throws -> [String: Int] {
        let receipt: AlphaBottleBatch.Receipt = try await api.send(
            "/community/v1/questions/batch-transitions", token: token, body: batch
        )
        return try batch.acceptedVersions(receipt)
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
