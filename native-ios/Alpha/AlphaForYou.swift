import AVFoundation
import CoreText
import CryptoKit
import MediaPlayer
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import PhotosUI
import ImageIO

// Both entry points resolve the same account-scoped push library.
struct AlphaPushShelf: View {
    let userID: String
    let token: String
    let locale: String
    let aiAllowed: Bool
    let onUnauthorized: () -> Void
    var body: some View {
        PushShelf(userID: userID,
                  service: ForYouService(token: token, language: ForYouLanguage(locale), aiAllowed: aiAllowed),
                  onUnauthorized: onUnauthorized)
            .id(userID + ":" + locale + ":" + String(aiAllowed))
    }
}

enum AlphaHomePushDestination {
    case recommendation(AlphaHomeRecommendation)
    case nearby
}

struct AlphaForYou: View {
    let userID: String
    let token: String
    let localeCode: String
    let aiAllowed: Bool
    let onUnauthorized: () -> Void
    @Binding var homePush: AlphaHomePushDestination?
    @Binding var withdrawnVideoKeys: Set<String>

    var body: some View {
        ForYouPage(
            userID: userID,
            service: ForYouService(token: token, language: ForYouLanguage(localeCode), aiAllowed: aiAllowed),
            onUnauthorized: onUnauthorized, homePush: $homePush, withdrawnVideoKeys: $withdrawnVideoKeys
        )
        .id(userID + ":" + localeCode + ":" + String(aiAllowed))
    }
}

// The home carousel and the reader must use the same validated reference,
// including the recommendation/session context of a learning card.
struct AlphaHomeRecommendation: Sendable {
    fileprivate let item: ForYouItem
    let day: String?
    var id: String { item.reference.itemID }
    var title: String { item.title }
    var isLearningCard: Bool { item.reference.kind == .personalized }
    var videoThumbnail: URL? { item.image }
    var videoKey: String { item.reference.playbackKey }
    var concern: String?
    var locale: String?
    var sourceCount: Int?
}

// Read both days in one captured time zone. A calendar day can be 23 or 25 hours.
struct AlphaHomeDays: Equatable, Sendable {
    let zone: TimeZone
    let today: String
    let yesterday: String
    let previousDay: Range<Date>

    init(now: Date = .now, zone: TimeZone = .current) {
        self.zone = zone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = zone
        formatter.formatOptions = [.withFullDate]
        today = formatter.string(from: now)
        let start = calendar.startOfDay(for: now)
        let previous = calendar.startOfDay(for: start.addingTimeInterval(-1))
        yesterday = formatter.string(from: previous)
        previousDay = previous..<start
    }
}

// One in-flight notification list per home refresh, shared by the two lanes.
// No open/read events and no conversation creation during discovery.
private actor AlphaHomeNotices {
    private var lookup: Task<[ForYouDelivery], Error>?

    func list(token: String) async throws -> [ForYouDelivery] {
        try Task.checkCancellation()
        if let lookup { return try await lookup.value }
        let request = Task {
            let list: ForYouDeliveryList = try await AlphaAPI().get("/notifications?limit=100", token: token)
            return list.items
        }
        lookup = request
        return try await request.value
    }
}

struct AlphaHomeFeed: Sendable {
    private let userID: String
    private let service: ForYouService
    private let notices = AlphaHomeNotices()
    let days: AlphaHomeDays

    init(userID: String, token: String, locale: String, days: AlphaHomeDays) {
        self.userID = userID
        self.days = days
        // Previews must not request video summaries or translate an article.
        service = ForYouService(token: token, language: ForYouLanguage(locale), aiAllowed: false)
    }

    private func cacheKey(_ kind: ForYouKind) -> String {
        "nuri.swiftAlpha.home.daily.v1.\(userID).\(service.language.code).\(kind.rawValue)"
    }

    // Keep only two opaque row IDs. Opening Home is not a history entry or a delivery.
    func remember(_ card: AlphaHomeRecommendation) {
        guard card.item.reference.kind != .personalized,
              let day = card.day, day == days.today || day == days.yesterday,
              ForYouReference.validID(userID) else { return }
        let key = cacheKey(card.item.reference.kind)
        var ids = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        ids = ids.filter { $0.key == days.today || $0.key == days.yesterday }
        ids[day] = card.id
        UserDefaults.standard.set(ids, forKey: key)
    }

    private func preview(_ response: ForYouEnvelope, kind: ForYouKind, day: String,
                         expectedID: String? = nil) async throws -> AlphaHomeRecommendation? {
        guard response.state == "ready", let card = response.card,
              (card.day ?? response.day) == day, response.day == nil || response.day == day,
              expectedID == nil || card.id == expectedID,
              let article = try await service.validateMedia(service.article(card, kind: kind)) else { return nil }
        var item = article.item
        if item.publicationDay == nil && item.published == nil { item.publicationDay = day }
        let history = ForYouHistory.read(userID: userID)
        guard !history.isHidden(item.id), history.disliked?.contains(item.id) != true else { return nil }
        if day == days.today && history.freshPicks([item], at: .now).isEmpty { return nil }
        let count = card.format == "summary" && card.summary_source == "summary"
            ? Set(article.links.map(\.url)).count : nil
        return AlphaHomeRecommendation(item: item, day: day, concern: card.concern, locale: card.locale,
                                       sourceCount: count)
    }

    struct Result: Sendable {
        let state: String
        let card: AlphaHomeRecommendation?
        let retry: Int
    }

    func canKeep(_ prior: AlphaHomeRecommendation?) -> Bool {
        guard let prior, prior.day == days.today else { return false }
        let history = ForYouHistory.read(userID: userID)
        return !history.isHidden(prior.item.id) && history.disliked?.contains(prior.item.id) != true
    }

    func today(video: Bool) async throws -> Result {
        let kind: ForYouKind = video ? .dailyVideo : .dailyPost
        let path = service.query(kind.endpoint, [("tz", days.zone.identifier), ("locale", service.language.code)])
        let response = try await service.dailyEnvelope(kind, path: path)
        try Task.checkCancellation()
        // A withdrawn video can return the same empty envelope as a day
        // without a pick. Once seen today, never substitute yesterday's clip.
        if video, response.state == "empty", ForYouReference.validID(userID),
           let seen = UserDefaults.standard.dictionary(forKey: cacheKey(kind))?[days.today] as? String,
           ForYouReference.validID(seen) {
            return Result(state: "unavailable", card: nil, retry: 5)
        }
        let current = try await preview(response, kind: kind, day: days.today)
        return Result(state: response.state ?? "unavailable", card: current,
                      retry: response.pollDelay)
    }

    // A delivery time, a cached title or an open date is only a hint. Require a
    // fresh, owner-authorized detail for the exact ID and civil day before display.
    private func yesterday(_ kind: ForYouKind) async throws -> AlphaHomeRecommendation? {
        let history = ForYouHistory.read(userID: userID)
        var candidates = history.recent + history.saved
#if !NURI_PUBLIC
        candidates = (history.deliveries ?? []) + candidates
#endif
        let cached = UserDefaults.standard.dictionary(forKey: cacheKey(kind))?[days.yesterday] as? String
        var tried = Set<String>()
        func resolve(_ id: String) async throws -> AlphaHomeRecommendation? {
            try Task.checkCancellation()
            guard ForYouReference.validID(id), tried.insert(id).inserted else { return nil }
            let path = service.query(kind.endpoint + "/" + id, [("locale", service.language.code)])
            do {
                let detail: ForYouEnvelope = try await AlphaAPI().get(path, token: service.token)
                return try await preview(detail, kind: kind, day: days.yesterday, expectedID: id)
            } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
            catch is CancellationError { throw CancellationError() }
            catch { return nil } // A missing or failed detail must not mask a different delivery.
        }
        if let cached, let row = try await resolve(cached) { return row }
        for item in candidates where !item.isBundled && item.reference.kind == kind {
            guard item.publicationDay == days.yesterday ||
                    days.previousDay.contains(item.published ?? item.seenAt) else { continue }
            if let row = try await resolve(item.reference.itemID) { return row }
            if tried.count >= 3 { break }
        }
        let deliveries = try await notices.list(token: service.token)
        for delivery in deliveries.prefix(100) {
            try Task.checkCancellation()
            let isPost = kind == .dailyPost
            guard delivery.kind == kind.rawValue || delivery.kind == "follow_up" ||
                    (isPost && (delivery.kind == "care" || delivery.kind == ForYouKind.personalized.rawValue)),
                  ForYouReference.validID(delivery.id),
                  let sent = ForYouService.stamp(delivery.sent_at), days.previousDay.contains(sent) else { continue }
            do {
                guard case .article(let item) = try await service.deliveredItem(delivery),
                      !history.isHidden(item.id), history.disliked?.contains(item.id) != true else { continue }
                // For a learning card the authenticated notification target is
                // authoritative. Its detail endpoint records a delivery on open.
                if isPost && item.reference.kind == .personalized {
                    return AlphaHomeRecommendation(item: item, day: days.yesterday, locale: item.contentLanguage)
                }
                if item.reference.kind == kind, let row = try await resolve(item.reference.itemID) { return row }
            } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        return nil
    }

    func fallback(video: Bool) async throws -> AlphaHomeRecommendation? {
        do {
            if let prior = try await yesterday(video ? .dailyVideo : .dailyPost) { return prior }
        } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
        catch is CancellationError { throw CancellationError() }
        catch { if video { throw error } }
        try Task.checkCancellation()
        guard !video else { return nil }
        // With no retrievable daily post, use the same real recommendations as
        // the push tab. Do not attribute a delivery day to an undated shelf item.
        switch await service.fetch(.personalized) {
        case .unauthorized: throw AlphaAPIError.unauthorized
        case .cards(_, let items, _):
            let history = ForYouHistory.read(userID: userID)
            guard let item = history.freshPicks(items, at: .now).first(where: {
                !history.isHidden($0.id) && history.disliked?.contains($0.id) != true
            }) else { return nil }
            return AlphaHomeRecommendation(item: item, day: nil, locale: item.contentLanguage)
        case .failed: throw AlphaAPIError.invalidResponse
        default: return nil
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

private enum PushFilter: String, CaseIterable {
    case all, articles, podcasts, videos, events

    var category: String { self == .events ? "activities" : rawValue }

    func label(_ lang: ForYouLanguage) -> String {
        switch self {
        case .all: return lang.copy("All", "全部", "全部")
        case .articles: return lang.copy("Articles", "图文", "圖文")
        case .podcasts: return lang.copy("Podcasts", "播客", "播客")
        case .videos: return lang.copy("Videos", "视频", "影片")
        case .events: return lang.copy("Events", "活动", "活動")
        }
    }

    func includes(_ item: ForYouItem) -> Bool {
        if self == .all { return true }
        switch item.reference.kind {
        case .dailyPost: return self == .articles || (self == .podcasts && item.hasPodcast == true)
        case .dailyVideo: return self == .videos
        case .localActivity: return self == .events
        case .personalized: return self == (item.reference.template == "U3" ? .podcasts : .articles)
        }
    }
}


// P01's editorial selection, not an inferred ranking of private recommendations.
// IDs and original copy are from Nuri's public learning library. Keep the visual
// subject with the article when a duplicate or a dismissed topic is replaced.
private struct PushEditorialTopic: Sendable {
    let id: String
    let cover: String
    let heading: (String, String, String)
    let question: (String, String, String)
    let editionSource: ReadingLibrary.Edition

    static let library: [Self] = [
        .init(id: "learn_picky_eating", cover: "ExplainPlate",
              heading: ("Picky eating", "挑食与进餐", "挑食與進餐"),
              question: ("What if my child only eats familiar foods?", "孩子只吃熟悉的食物，怎么办？", "孩子只吃熟悉的食物，怎麼辦？"),
              editionSource: ReadingLibrary.learn_picky_eating),
        .init(id: "learn_sleep_routine", cover: "ExplainChoice",
              heading: ("Bedtime", "睡前时光", "睡前時光"),
              question: ("What helps a child settle at bedtime?", "怎样让孩子安心入睡？", "怎樣讓孩子安心入睡？"),
              editionSource: ReadingLibrary.learn_sleep_routine),
        .init(id: "learn_big_feelings", cover: "ExplainTimer",
              heading: ("Big feelings", "情绪与沟通", "情緒與溝通"),
              question: ("What if turning off a cartoon leads to tears?", "关掉动画片，孩子就哭？", "關掉動畫片，孩子就哭？"),
              editionSource: ReadingLibrary.learn_big_feelings),
        .init(id: "learn_serve_and_return", cover: "ExplainRabbit",
              heading: ("Connecting through play", "亲子互动", "親子互動"),
              question: ("How can I follow my child’s lead?", "孩子指着东西时，我怎么接话？", "孩子指著東西時，我怎麼接話？"),
              editionSource: ReadingLibrary.learn_serve_and_return),
        .init(id: "learn_tantrum_boundaries", cover: "ExplainOptions",
              heading: ("Setting limits", "行为与边界", "行為與界線"),
              question: ("How can I set a limit during a tantrum?", "孩子发脾气时，怎么守住规则？", "孩子發脾氣時，怎麼守住規則？"),
              editionSource: ReadingLibrary.learn_tantrum_boundaries),
        .init(id: "learn_language_milestones", cover: "ExplainArms",
              heading: ("Early communication", "语言与沟通", "語言與溝通"),
              question: ("Besides words, what else should I notice?", "除了会说几个词，还可以观察什么？", "除了會說幾個詞，還可以觀察什麼？"),
              editionSource: ReadingLibrary.learn_language_milestones),
        .init(id: "learn_home_safety", cover: "ExplainWindow",
              heading: ("Safer spaces", "居家安全", "居家安全"),
              question: ("What changes once my child starts climbing?", "孩子会爬了，家里要检查哪里？", "孩子會爬了，家裡要檢查哪裡？"),
              editionSource: ReadingLibrary.learn_home_safety),
        .init(id: "learn_development_milestones", cover: "ExplainRoll",
              heading: ("Growing skills", "成长里程碑", "成長里程碑"),
              question: ("Which skills is my child practicing now?", "怎么发现孩子正在学的新本领？", "怎麼發現孩子正在學的新本領？"),
              editionSource: ReadingLibrary.learn_development_milestones),
    ]

    static func discovery(on day: Date) -> [Self] {
        guard !library.isEmpty else { return [] }
        let calendar = Calendar(identifier: .gregorian)
        // Normalize both endpoints to local midnights. An era ordinal can
        // change at a UTC boundary while the reader's civil day is unchanged.
        let epoch = calendar.startOfDay(for: Date(timeIntervalSince1970: 0))
        let index = calendar.dateComponents([.day], from: epoch, to: calendar.startOfDay(for: day)).day ?? 0
        let offset = ((index * 3) % library.count + library.count) % library.count
        return Array(library[offset...]) + Array(library[..<offset])
    }

    func preview(_ language: ForYouLanguage) -> ForYouItem {
        let title = language.copy(heading.0, heading.1, heading.2)
        let line = language.copy(question.0, question.1, question.2)
        let ref = ForYouReference(kind: .personalized, itemID: id, template: "U2", publicTopic: true)
        return ForYouItem(reference: ref, title: line, topicTitle: title, topicQuestion: line,
                          contentLanguage: language.code)
    }

    func edition(_ language: ForYouLanguage) -> ForYouArticle {
        var item = preview(language)
        item.hasNarration = true
        return editionSource.make(item, language)
    }
}

// P01 is one layout shared by all five filters. Data from the API always
// retains its own identity. Bundled artwork is never copied to a wire card.
private struct P01Topic: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let item: ForYouItem?
    let url: URL?
    var coverAsset: String
    var guide: ForYouPublicGuide?

    static func key(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(String.init).joined()
    }

    init(item: ForYouItem) {
        self.item = item
        id = item.id
        title = item.topicTitle ?? item.title
        subtitle = item.topicQuestion ?? (item.topicTitle == nil ? item.summary : item.title)
        coverAsset = item.p01CoverAsset
        url = nil
    }
    init(guide: ForYouPublicGuide) {
        self.guide = guide
        id = guide.url.absoluteString
        title = guide.title
        subtitle = guide.subtitle ?? guide.url.host
        item = nil
        url = guide.url
        coverAsset = ""
    }
}

private extension ForYouItem {
    var presentationCover: String? {
        if let pick = localPick { return pick.coverAsset }
        if let reading = p01Reading { return reading.cover }
        if let exactIllustration { return exactIllustration }
        if reference.edition == nil, let topic = reference.editorial { return topic.cover }
        return nil
    }

    var p01CoverAsset: String { presentationCover ?? "" }

    var isBundled: Bool { localPick != nil || p01Reading != nil }
    var isActivity: Bool { reference.kind == .localActivity }

    // A P01 topic has its own placement below the carousel. Decide by
    // editorial role, never by truncating the list of available cards.
    var isBundledTopic: Bool {
        switch p01Reading {
        case .firstBite, .reread, .cartoons: return true
        default: break
        }
        switch localPick {
        case .picnic, .hello, .soup, .slide, .sprout, .bear, .picture, .goodbye, .colors: return true
        default: return false
        }
    }
}

private extension PushLocalPick {
    func preview(_ l: ForYouLanguage) -> ForYouItem {
        let kind: ForYouKind = isFilm ? .dailyVideo : (isAudio ? .personalized : .localActivity)
        let ref = ForYouReference(kind: kind, itemID: "local_" + rawValue,
                                  template: isAudio ? "U3" : nil)
        return ForYouItem(reference: ref, title: title(l), topicTitle: heading(l), topicQuestion: title(l),
                          contentLanguage: l.code, localPick: self)
    }
}

private struct ForYouPage: View {
    @Environment(\.scenePhase) private var scenePhase
    let userID: String
    let service: ForYouService
    let onUnauthorized: () -> Void

    @Binding var homePush: AlphaHomePushDestination?
    @Binding var withdrawnVideoKeys: Set<String>
    @State private var homeFocus: AlphaHomeRecommendation?
    @State private var today: [ForYouItem] = []
    @State private var feedDay = Calendar.current.startOfDay(for: .now)
    @State private var history = ForYouHistory()
    @State private var showingSaved = false
    @State private var loading = true
    private struct PendingPick: Equatable {
        let generation: UUID
        let seconds: Int
    }
    @State private var pending: [ForYouKind: PendingPick] = [:]
    @State private var failed = false
    private struct ReaderRoute: Identifiable {
        let item: ForYouItem
        let listen: Bool
        var homeCard: AlphaHomeRecommendation? = nil
        var podcast = false
        var bundledReading = false
        var prior = false
        var id: String { item.id }
    }
    @State private var selected: ReaderRoute?
    @State private var loadID: UUID?
    @State private var activityClock = Date.now
#if !NURI_PUBLIC
    @State private var eventText = AlphaEventTranslations()
    private var eventRequest: AlphaEventTranslations.Request? {
        .init(token: service.token, language: language.code, allowed: service.aiAllowed,
              sources: picks.compactMap(\.eventSource))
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
        // A concurrent shelf refresh can finish after a detail has disappeared.
        // Filter stale editions before deduplication so a new edition can win.
        history.freshPicks(today.filter {
            !withdrawnVideoKeys.contains($0.reference.playbackKey) && !excludedEditions.contains($0.reference.playbackKey)
        }, at: activityClock)
    }

    private var nextActivityEnd: Date? {
        let displayed = today + remotePrevious.values.flatMap { $0 }
        return displayed.compactMap(\.activityEnd).filter { $0 > activityClock }.min()
    }

    @State private var filter: PushFilter = .all
    @State private var checked: [String: ForYouItem] = [:]
    @State private var excludedEditions: Set<String> = []
    @State private var eventHistoryAllowed = false
    @State private var learningIndexAvailable = false
    @State private var remotePrevious: [PushFilter: [ForYouItem]] = [:]
    @State private var publicPage = P01PublicPage(cards: [], items: [])
    @State private var publicScope: [String] = []
    private var pageScope: [String] { [loadID?.uuidString ?? "", filter.category, language.code] }
    private var activePage: P01PublicPage {
        publicScope == pageScope ? publicPage : P01PublicPage(cards: [], items: [])
    }
    private var publicGuides: [ForYouPublicGuide] { activePage.items.filter(\.isCurrent) }

    // These are reviewed links. Never turn them into server reader or bookmark IDs.
    private enum Lead: Identifiable {
        case article(ForYouItem)
        case guide(ForYouPublicGuide)

        var id: String {
            switch self {
            case .article(let item): return item.id
            case .guide(let guide): return "public:" + guide.url.absoluteString
            }
        }
    }

    private func matchingGuides(_ cards: [ForYouItem]) -> [ForYouPublicGuide] {
        let available = activePage.cards
        guard !available.isEmpty else { return [] }
        let native = cards + highlights(excluding: cards)
        var urls = Set(native.flatMap(\.displaySources))
        var titles = Set(native.map { P01Topic.key($0.title) } + native.compactMap { $0.topicTitle.map(P01Topic.key) })
        return available.filter { guide in
            let key = ForYouItem.sourceKey(guide.url)
            return guide.isCurrent && !urls.contains(key) && titles.insert(P01Topic.key(guide.title)).inserted
                && urls.insert(key).inserted
        }
    }

    private func leadRows(_ cards: [ForYouItem]) -> [Lead] {
        let matches = matchingGuides(cards)
        guard !matches.isEmpty else { return cards.map(Lead.article) }
        // Insert reviewed links without dropping existing cards. Public
        // events follow the native mix and stay separate from reading links.
        let mixed = filter == .all
        let split = cards.firstIndex { $0.isBundled || (mixed && $0.isActivity) } ?? cards.endIndex
        var rows = cards[..<split].map(Lead.article)
        rows += matches.filter { !(mixed && $0.isActivity) }.map(Lead.guide)
        rows += cards[split...].map(Lead.article)
        if mixed { rows += matches.filter(\.isActivity).map(Lead.guide) }
        return rows
    }

    private func selectFilter(_ option: PushFilter) {
        if filter != option { homeFocus = nil }
        filter = option
    }
    @State private var bookmark: ForYouItem?
    @ScaledMetric(relativeTo: .body) private var coverTitleHeight: CGFloat = 62

    private func highlights(excluding picks: [ForYouItem]) -> [ForYouItem] {
        let visible = visibleToday
        var excluded = Set(visible.filter { $0.topicSelected != true }.map { $0.reference.itemID })
        // Feedback may refer to a different recommendation of this same article.
        for key in (history.hiddenKeys ?? []) + Array(history.disliked ?? []) {
            let parts = key.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2, parts[0] == "learning_card" { excluded.insert(String(parts[1])) }
        }
        excluded.formUnion(picks.map { $0.reference.itemID })
        var rows: [ForYouItem] = []
        for item in visible where item.topicSelected == true && filter.includes(item) {
            guard !history.isHidden(item.id), history.disliked?.contains(item.id) != true,
                  excluded.insert(item.reference.itemID).inserted else { continue }
            rows.append(item)
        }
        return rows
    }

    // Landing from Home keeps the exact selection first even when the
    // parallel feed refresh changes the order or rolls over to a newer issue.
    // Don't mutate today's feed, the delivery history or the playback queue.
    private var focusedItem: ForYouItem? {
        guard let item = homeFocus?.item, filter.includes(item),
              !withdrawnVideoKeys.contains(item.reference.playbackKey),
              !excludedEditions.contains(item.reference.playbackKey),
              !history.isHidden(item.id), history.disliked?.contains(item.id) != true else { return nil }
        return item
    }

    private var currentPicks: [ForYouItem] {
        // Apply the lane first. A duplicate in a different lane must not take
        // the only slot in this one, especially when the user has saved it.
        let candidates = today.filter {
            $0.topicSelected != true && filter.includes($0) && history.disliked?.contains($0.id) != true &&
            !withdrawnVideoKeys.contains($0.reference.playbackKey) &&
            !excludedEditions.contains($0.reference.playbackKey)
        }
        let rows = history.freshPicks(candidates, at: activityClock)
        guard let focus = focusedItem else { return rows }
        return [focus] + rows.filter { row in
            row.id != focus.id && (focus.contentFingerprint == nil || row.contentFingerprint != focus.contentFingerprint)
        }
    }

    private var previousCandidates: [ForYouItem] {
        var rows = history.recent + history.saved
#if !NURI_PUBLIC
        rows += history.deliveries ?? []
#endif
        // Home keeps opaque IDs only. They are hints for a read-only check,
        // never dates or titles inferred from the time the app was opened.
        if service.aiAllowed && ForYouReference.validID(userID) {
            let days = AlphaHomeDays(now: activityClock)
            for kind: ForYouKind in [.dailyPost, .dailyVideo] {
                let key = "nuri.swiftAlpha.home.daily.v1.\(userID).\(language.code).\(kind.rawValue)"
                if let id = UserDefaults.standard.dictionary(forKey: key)?[days.yesterday] as? String,
                   ForYouReference.validID(id), !rows.contains(where: { $0.reference.kind == kind && $0.reference.itemID == id }) {
                    rows.append(ForYouItem(reference: ForYouReference(kind: kind, itemID: id),
                                           title: "", publicationDay: days.yesterday, seenAt: days.previousDay.lowerBound))
                }
            }
        }
        let muted = Set(((history.hiddenKeys ?? []) + Array(history.disliked ?? [])).map {
            $0.split(separator: ":", maxSplits: 2).prefix(2).joined(separator: ":")
        })
        let blocked = withdrawnVideoKeys.union(excludedEditions)
        let available = rows.filter { item in
            let ref = item.reference
            guard !item.isBundled, !blocked.contains(ref.playbackKey), ref.template != "U7", ref.publicTopic != true,
                  !muted.contains(ref.kind.rawValue + ":" + ref.itemID),
                  ForYouReference.validID(ref.itemID), !item.hasEnded(at: activityClock),
                  item.contentLanguage == nil || item.contentLanguage == language.code else { return false }
            // The legacy event detail endpoint records an open. Only the new
            // read-only index may re-offer events, never an old venue cache.
            guard ref.kind != .localActivity, service.aiAllowed else { return false }
            if filter == .podcasts, ref.kind == .dailyPost, item.hasPodcast == nil { return true }
            return filter.includes(item)
        }.sorted { ($0.lastRecommendedAt ?? $0.seenAt) > ($1.lastRecommendedAt ?? $1.seenAt) }
        var used = Set<String>()
        return available.filter { used.insert($0.reference.playbackKey).inserted }
    }

    private var previousPicks: [ForYouItem] {
        // An explicit answer (even empty) takes precedence over older local
        // references. A server can revoke a card without deleting its history.
        if let rows = remotePrevious[filter] {
            let suppressed = (history.hiddenKeys ?? []) + Array(history.disliked ?? [])
            let eligible = rows.filter { row in
                let ref = row.reference
                guard !withdrawnVideoKeys.contains(ref.playbackKey), !excludedEditions.contains(ref.playbackKey),
                      ref.kind != .localActivity || eventHistoryAllowed,
                      !suppressed.contains(row.id) else { return false }
                return ref.kind != .personalized || !suppressed.contains { $0.hasPrefix("learning_card:" + ref.itemID + ":") }
            }
            return history.picks(eligible, at: activityClock)
        }
        let valid = previousCandidates.compactMap { original -> ForYouItem? in
            let ref = original.reference
            // A detail request records a learning delivery. Only reuse an edition
            // still authorized by this refresh, never a cached title on its own.
            if ref.kind == .personalized {
                guard learningIndexAvailable,
                      var live = today.first(where: { $0.reference.sameEdition(as: ref) && filter.includes($0) })
                else { return nil }
                live.seenAt = original.seenAt
                live.lastRecommendedAt = original.lastRecommendedAt
                live.recommendedAt = original.recommendedAt
                live.publicationDay = original.publicationDay ?? live.publicationDay
                return live
            }
            guard let item = checked[ref.playbackKey], filter.includes(item),
                  !withdrawnVideoKeys.contains(item.reference.playbackKey),
                  !excludedEditions.contains(item.reference.playbackKey) else { return nil }
            return item
        }
        return history.picks(valid, at: activityClock)
    }

    // Keep this separate from the live feed and from all metrics. Reusing a
    // recommendation must not refresh its age or make it a delivery for today.
    private var needsPrevious: Bool {
        let rows = currentPicks
        return filter == .all ? rows.allSatisfy(\.isActivity) : rows.isEmpty
    }

    private var historyLookup: [String] {
        guard let loadID, needsPrevious, remotePrevious[filter] == nil,
              service.aiAllowed || (filter == .events && eventHistoryAllowed) else { return [] }
        let refs = previousCandidates.filter { $0.reference.kind != .personalized }
        return [loadID.uuidString, filter.rawValue] + refs.prefix(5).map { $0.reference.playbackKey }
    }

    @MainActor private func recoverPrevious(_ lookup: [String]) async {
        guard let generation = loadID, !lookup.isEmpty, lookup == historyLookup else { return }
        let lane = filter
        let days = AlphaHomeDays(now: activityClock)
        do {
            // A fast current response cancels the history request before it starts.
            try await Task.sleep(nanoseconds: 220_000_000)
            let rows = try await service.recentReadable(lane, days: days)
            guard !Task.isCancelled, loadID == generation, filter == lane,
                  days.today == AlphaHomeDays().today else { return }
            remotePrevious[lane] = rows
            return
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled && loadID == generation { onUnauthorized() }
            return
        } catch is CancellationError { return }
        catch AlphaAPIError.http(403, _) {
            if !Task.isCancelled && loadID == generation { remotePrevious[lane] = [] }
            return
        } catch {
            // Compatible with the earlier Alpha service (404) and outages.
            guard !Task.isCancelled, loadID == generation, filter == lane else { return }
        }
        let probe = ForYouService(token: service.token, language: language, aiAllowed: false)
        let originals = previousCandidates.filter { $0.reference.kind != .personalized }.prefix(5)
        for original in originals {
            guard !Task.isCancelled, loadID == generation, filter == lane, needsPrevious else { return }
            let key = original.reference.playbackKey
            if checked[key] != nil || excludedEditions.contains(key) { continue }
            do {
                guard var item = try await probe.previousPreview(original) else { continue }
                guard !Task.isCancelled, loadID == generation else { return }
                item.seenAt = original.seenAt
                item.lastRecommendedAt = original.lastRecommendedAt
                checked[key] = item
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled && loadID == generation { onUnauthorized() }
                return
            } catch is CancellationError { return }
            catch let error as AlphaAPIError where error.isTransient { return }
            catch { continue }
        }
    }

    private var offlinePicks: [ForYouItem] {
        switch filter {
        case .all, .articles:
            return P01Reading.allCases.map { $0.preview(language) }
        case .podcasts, .videos, .events:
            return PushLocalPick.library(filter).map { $0.preview(language) }
        }
    }

    // A starter is a presentation choice, never a delivery, a new date on an
    // old issue or an ID to send back to the recommendation service.
    private var selection: (rows: [ForYouItem], previousIDs: Set<String>) {
        let live = currentPicks
        let mixed = filter == .all
        // Activity batches arrive independently. Keep the reading carousel
        // stable while those requests finish, including a pending history read.
        var rows = mixed ? live.filter { !$0.isActivity } : live
        var events = mixed ? live.filter(\.isActivity) : []
        var previousIDs = Set<String>()
        if rows.isEmpty {
            let prior = previousPicks
            rows = mixed ? prior.filter { !$0.isActivity } : prior
            previousIDs.formUnion(rows.map(\.id))
            if mixed && events.isEmpty {
                events = prior.filter(\.isActivity)
                previousIDs.formUnion(events.map(\.id))
            }
        }
        if rows.isEmpty {
            rows = visibleToday.filter {
                $0.topicSelected == true && filter.includes($0) && !(mixed && $0.isActivity)
            }
        }
        // Show the complete set of distinct covers. A shared placeholder
        // image is not evidence that two recommendations are the same.
        var ids = Set((rows + events).map(\.id))
        var names = Set((rows + events).map { P01Topic.key($0.title) })
        func addBundled(_ item: ForYouItem) {
            guard !item.isBundledTopic, !history.isHidden(item.id),
                  history.disliked?.contains(item.id) != true,
                  ids.insert(item.id).inserted, names.insert(P01Topic.key(item.title)).inserted
            else { return }
            rows.append(item)
        }
        for item in offlinePicks { addBundled(item) }
        rows += events
        if mixed {
            // Keep the authored reading order, then offer the other on-device
            // formats after nearby events. Do not repeat the same local artwork.
            var artwork = Set(rows.filter(\.isBundled).map(\.p01CoverAsset))
            for pick in PushLocalPick.library(.podcasts) + PushLocalPick.library(.videos) {
                let item = pick.preview(language)
                if !item.isBundledTopic && artwork.insert(item.p01CoverAsset).inserted { addBundled(item) }
            }
        }
        return (rows, previousIDs)
    }

    private var picks: [ForYouItem] { selection.rows }

    // A reviewed guide opens its own public URL. Live topics preserve their
    // complete authorization context. Only missing slots use on-device material.
    private func visibleTopics(excluding eligibleCards: [ForYouItem], displayed leads: [Lead]? = nil) -> [P01Topic] {
        let shown = leads ?? leadRows(eligibleCards)
        let cards = shown.compactMap { row -> ForYouItem? in
            if case .article(let card) = row { return card }
            return nil
        }
        let displayed = shown.compactMap { row -> ForYouPublicGuide? in
            if case .guide(let guide) = row { return guide }
            return nil
        }
        var topics = [P01Topic]()
        var ids = Set(cards.map(\.id))
        var names = Set(cards.map { P01Topic.key($0.title) })
        var artwork = Set(cards.map(\.p01CoverAsset))
        func add(_ topic: P01Topic) {
            let title = P01Topic.key(topic.title)
            let subtitle = topic.subtitle.map(P01Topic.key) ?? ""
            guard topics.count < 3, !title.isEmpty, !names.contains(title),
                  subtitle.isEmpty || !names.contains(subtitle), !ids.contains(topic.id) else { return }
            ids.insert(topic.id)
            names.insert(title)
            if !subtitle.isEmpty { names.insert(subtitle) }
            artwork.insert(topic.coverAsset)
            topics.append(topic)
        }
        for item in highlights(excluding: cards) where topics.count < 3 {
            add(P01Topic(item: item))
        }
        var usedURLs = Set((cards + topics.compactMap(\.item)).flatMap(\.displaySources))
        usedURLs.formUnion(displayed.map { ForYouItem.sourceKey($0.url) })
        names.formUnion(displayed.map { P01Topic.key($0.title) })
        for guide in publicGuides where topics.count < 3 && !usedURLs.contains(ForYouItem.sourceKey(guide.url)) {
            add(P01Topic(guide: guide))
        }
        // Keep the daily rotation for returning readers. The P01 starter set
        // is the first visit and empty-library fallback, not a daily delivery.
        if (filter == .all || filter == .articles) && !history.recent.isEmpty {
            let muted = (history.hiddenKeys ?? []) + Array(history.disliked ?? [])
            let known = Set((cards + today).map { $0.reference.itemID })
            for topic in PushEditorialTopic.discovery(on: feedDay) where topics.count < 3 {
                let item = topic.preview(language)
                guard !known.contains(topic.id), !excludedEditions.contains(item.reference.playbackKey),
                      !muted.contains(where: { $0.hasPrefix("learning_card:" + topic.id + ":") })
                else { continue }
                add(P01Topic(item: item))
            }
        }
        let options = offlinePicks
        let candidates = options.filter(\.isBundledTopic) + options.filter { !$0.isBundledTopic }
        // Prefer starters whose own illustrations are not already visible.
        for item in candidates where topics.count < 3 && !artwork.contains(item.p01CoverAsset) {
            add(P01Topic(item: item))
        }
        for item in candidates where topics.count < 3 {
            add(P01Topic(item: item))
        }
        return topics
    }

    private func receiveHomePush() {
        guard let destination = homePush else { return }
        // Consume once. Dismissing the reader, refreshing, or revisiting this
        // tab must never present the same route again.
        homePush = nil
        switch destination {
        case .nearby:
            filter = .events
        case .recommendation(let card):
            guard service.aiAllowed else { return }
            filter = PushFilter.allCases.first { $0 != .all && $0.includes(card.item) } ?? .all
            selected = ReaderRoute(item: card.item, listen: false, homeCard: card)
        }
    }

    var body: some View {
        GeometryReader { frame in
            VStack(spacing: 0) {
                header
                ScrollView(showsIndicators: false) { content }
                    .refreshable {
                        homeFocus = nil
                        await refresh()
                    }
            }
            .padding(.top, max(45, frame.safeAreaInsets.top - 18))
            .ignoresSafeArea(.container, edges: .top)
        }
        .background {
            Color(red: 244/255, green: 237/255, blue: 229/255).ignoresSafeArea()
            ForYouBackdrop(asset: "PushUnifiedBackdrop").opacity(0.82)
        }
#if !NURI_PUBLIC
        .sheet(item: $bookmark) { captured in
            PushShelfPicker(userID: userID, item: captured, service: service, onUnauthorized: onUnauthorized) {
                history = ForYouHistory.read(userID: userID)
            }
        }
#endif


        .navigationBarHidden(true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("alpha-push-hub")
        .fullScreenCover(isPresented: $showingSaved, onDismiss: {
            history = ForYouHistory.read(userID: userID)
        }) {
            PushShelf(userID: userID, service: service, onUnauthorized: onUnauthorized)
        }
        .fullScreenCover(item: $selected) { route in
            if let reading = route.item.p01Reading {
                P01ReadingView(reading: reading, service: service, autoplay: route.listen,
                                onUnauthorized: onUnauthorized, onExit: { selected = nil })
            } else if let pick = route.item.localPick {
                PushLocalReader(pick: pick, service: service, autoplay: route.listen,
                                onUnauthorized: onUnauthorized, onExit: { selected = nil })
            } else {
                detail(route)
            }
        }
        .task(id: historyLookup) { [lookup = historyLookup] in await recoverPrevious(lookup) }
        .task(id: pageScope) { [scope = pageScope, lane = filter] in
            guard loadID != nil else { return }
            let page = (try? await service.discoverGuides(lane)) ?? P01PublicPage(cards: [], items: [])
            guard !Task.isCancelled, scope == pageScope else { return }
            publicPage = page
            publicScope = scope
        }
        .task(id: activePage.nextExpiry) {
            // Re-evaluate both independently released rows and artwork as grants expire.
            while let deadline = activePage.nextExpiry, !Task.isCancelled {
                if deadline > Date() { await waitForActivityEnd(deadline) }
                guard !Task.isCancelled else { return }
                activityClock = .now
                if activePage.nextExpiry == deadline { break }
            }
        }
        .task(id: [service.token, String(feedDay.timeIntervalSince1970)]) { await refresh() }
        .task(id: activePick(.dailyPost)) { [request = activePick(.dailyPost)] in
            await resumePick(.dailyPost, request)
        }
        .task(id: activePick(.dailyVideo)) { [request = activePick(.dailyVideo)] in
            await resumePick(.dailyVideo, request)
        }
        .task(id: activePick(.personalized)) { [request = activePick(.personalized)] in
            await resumePick(.personalized, request)
        }
#if !NURI_PUBLIC
        .task(id: eventRequest) { [request = eventRequest] in
            await eventText.load(request) { eventText = $0 }
        }
#endif
        .onAppear {
            checkDay()
            receiveHomePush()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in checkDay() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in checkDay() }
        .task(id: nextActivityEnd) {
            guard let end = nextActivityEnd else { return }
            await waitForActivityEnd(end)
            if !Task.isCancelled { activityClock = .now }
        }
    }

    private func checkDay() {
        history = ForYouHistory.read(userID: userID)
        activityClock = .now
        let day = Calendar.current.startOfDay(for: activityClock)
        if day != feedDay {
            loadID = nil
            pending = [:]
            homeFocus = nil
            today = []
            checked = [:]
            remotePrevious = [:]
            publicScope = []
            publicPage = P01PublicPage(cards: [], items: [])
            learningIndexAvailable = false
            eventHistoryAllowed = false
            feedDay = day
            filter = .all
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 0) {
                Text(language.pageTitle).font(NuriTheme.font(30, bold: true))
                    .foregroundStyle(NuriTheme.title).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Button { showingSaved = true } label: {
                    HStack(spacing: 6) {
                        Image("PushP01Shelf").resizable().frame(width: 12.76, height: 17.16)
                            .frame(width: 22, height: 22)
                        Text(language.copy("My Favorites", "我的收藏", "我的收藏"))
                            .font(NuriTheme.font(16, bold: true)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(NuriTheme.accent)
                    .accessibilityIdentifier("push-saved-toggle")
            }
            .padding(.leading, 24).padding(.trailing, 22).frame(minHeight: 44)
            HStack(spacing: 0) {
                ForEach(PushFilter.allCases, id: \.self) { option in
                    if option != .all { Spacer(minLength: 0) }
                    let active = filter == option
                    Button { selectFilter(option) } label: {
                        Text(option.label(language))
                            .font(active ? NuriTheme.font(18, bold: true) : NuriTheme.font(16).weight(.medium))
                            .foregroundStyle(active ? NuriTheme.title : NuriTheme.secondary)
                            .lineLimit(1).minimumScaleFactor(0.72)
                            .frame(width: language.code == "en" ? 56 : 44).frame(minHeight: 40).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .accessibilityIdentifier("push-filter-" + option.rawValue)
                }
            }
            .padding(.leading, 20).padding(.trailing, 14)
        }
    }

    private var content: some View {
        let (cards, previousIDs) = selection
        let leads = leadRows(cards)
        let topics = visibleTopics(excluding: cards, displayed: leads)
        let mixedDates = !previousIDs.isEmpty || (focusedItem != nil && homeFocus?.day != AlphaHomeDays().today)
        let heading = !previousIDs.isEmpty ? language.copy("Recent picks", "近期推荐", "近期推薦")
            : mixedDates ? language.copy("For you", "推荐给您", "推薦給您")
            : language.copy("Today’s picks", "今日推荐", "今日推薦")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(heading)
                    .font(NuriTheme.font(24, bold: true)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !mixedDates {
                    Text(dateLabel).font(NuriTheme.font(14)).foregroundStyle(Color(red: 81/255, green: 51/255, blue: 68/255))
                        .lineLimit(1).minimumScaleFactor(0.72)
                }
            }.frame(minHeight: 36)
                .padding(.leading, 22).padding(.trailing, 20).padding(.top, 16)
                .padding(.bottom, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(leads.enumerated()), id: \.element.id) { index, row in
                        switch row {
                        case .article(let item):
                            todayCard(item, index: index, previous: previousIDs.contains(item.id))
                        case .guide(let guide):
                            publicCard(guide, index: index)
                        }
                    }
                }.padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 10)
            }.id(filter)
            Text(language.copy("Hot topics", "热门话题", "熱門話題"))
                .font(NuriTheme.font(24, bold: true)).frame(minHeight: 34)
                .accessibilityAddTraits(.isHeader).padding(.leading, 22).padding(.top, 14).padding(.bottom, 13)
            VStack(spacing: 7) {
                ForEach(Array(topics.enumerated()), id: \.element.id) { index, topic in
                    let art = PushArtwork(primary: topic.item?.shelfImage, page: topic.item?.previewPage ?? topic.url,
                                          purpose: topic.item?.artworkPurpose ?? .cover,
                                          edition: topic.item?.reference.edition,
                                          sessionCover: topic.item?.sessionCover, expiresAt: topic.item?.coverExpiry, fallbackAsset: topic.item?.presentationCover,
                                          artLabel: topic.item?.sessionCover != nil || topic.coverAsset.hasPrefix("Explain") ? illustrationLabel : nil, compactArt: true)
                    if let guide = topic.guide {
                        Link(destination: guide.url) {
                            topicRow(topic.title, subtitle: topic.subtitle, artwork: publicArt(guide, compact: true))
                        }
                            .buttonStyle(.plain)
                            .accessibilityHint(language.copy("Open original article", "打开原文", "開啟原文"))
                            .accessibilityIdentifier("push-topic-\(index)")
                    } else if let item = topic.item {
                        Button {
                            selected = ReaderRoute(item: item, listen: item.localPick?.isAudio == true,
                                                   bundledReading: item.reference.editorial != nil)
                        } label: { topicRow(topic.title, subtitle: topic.subtitle, artwork: art) }
                            .buttonStyle(.plain)
                            .accessibilityLabel([topic.title, topic.subtitle].compactMap { $0 }.joined(separator: ", "))
                            .accessibilityIdentifier("push-topic-\(index)")
                    }
                }
            }.padding(.horizontal, 18)
        }
        .foregroundStyle(NuriTheme.title)
        .padding(.bottom, 18)
    }


    private func caption(_ item: ForYouItem, previous: Bool) -> String {
        if let reading = item.p01Reading { return reading.caption(language) }
        if let local = item.localPick { return local.label(language) }
        var label = filter == .podcasts && item.hasPodcast == true
            ? language.copy("Podcast", "播客", "播客") : item.displayLabel(language)
        if previous {
            if let day = item.publicationDay, ForYouService.dateOnly(day) {
                label = day + " · " + label
            } else if let date = item.published ?? item.recommendedAt ?? item.lastRecommendedAt ?? (item.deliveryID == nil ? nil : item.seenAt) {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: language.code)
                formatter.dateStyle = .medium
                label = formatter.string(from: date) + " · " + label
            }
        }
        if homeFocus?.item.id == item.id, homeFocus?.day == AlphaHomeDays().yesterday {
            label = language.copy("Yesterday · ", "昨日 · ", "昨日 · ") + label
        }
#if !NURI_PUBLIC
        if !previous, filter != .podcasts, item.canListen, let n = item.shelfMinutes {
            return label + language.copy(" · \(n) min", " · \(n) 分钟", " · \(n) 分鐘")
        }
#endif
        return label
    }

    @ViewBuilder private func pickCover(_ item: ForYouItem) -> some View {
        if let local = item.localPick {
            PushLocalCover(pick: local)
        } else {
            PushArtwork(primary: item.shelfImage, page: item.previewPage, purpose: item.artworkPurpose,
                        edition: item.reference.edition, sessionCover: item.sessionCover, expiresAt: item.coverExpiry,
                        fallbackAsset: item.presentationCover,
                        artLabel: item.sessionCover != nil || item.p01CoverAsset.hasPrefix("Explain") ? illustrationLabel : nil)
        }
    }

    private func pillTitle(_ item: ForYouItem, podcast: Bool) -> String {
        if item.localPick?.isFilm == true { return language.copy("Play", "播放", "播放") }
        if podcast || item.localPick?.isAudio == true { return language.copy("Podcast", "听播客", "聽播客") }
        return language.copy("Listen", "听全文", "聽全文")
    }

    private var illustrationLabel: String {
        language.copy("AI illustration", "AI 示意图", "AI 示意圖")
    }

    private func publicArt(_ guide: ForYouPublicGuide, compact: Bool) -> PushArtwork {
        let asset = compact ? guide.thumbnail ?? guide.cover : guide.cover
        let art = asset.flatMap { $0.expiresAt > Date() ? $0 : nil }
        // No bearer token, page scraping, saved copy, or fallback to an unapproved slot.
        return PushArtwork(primary: art?.url, page: nil, purpose: .cover,
                           edition: art.flatMap { PushEdition($0.cacheKey, guide.version) },
                           artLabel: art.map { $0.generated ? illustrationLabel : $0.credit },
                           compactArt: compact, artAlt: art?.alt)
    }

    private func cardGradient(_ index: Int) -> LinearGradient {
        let tint = [Color(red: 50/255, green: 20/255, blue: 9/255),
                    Color(red: 13/255, green: 17/255, blue: 30/255),
                    Color(red: 45/255, green: 23/255, blue: 11/255)][index % 3]
        return LinearGradient(stops: [
            .init(color: .clear, location: 0.46),
            .init(color: tint.opacity(index == 0 ? 0.32 : 0.28), location: 0.68),
            .init(color: tint.opacity(index == 0 ? 0.70 : 0.65), location: 0.88),
            .init(color: tint.opacity(index == 0 ? 0.87 : 0.86), location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }

    private func publicCard(_ guide: ForYouPublicGuide, index: Int) -> some View {
        let card = RoundedRectangle(cornerRadius: 24)
        return Link(destination: guide.url) {
            publicArt(guide, compact: false)
                .overlay(cardGradient(index))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(guide.url.host ?? "", systemImage: "arrow.up.right")
                            .font(NuriTheme.font(12).weight(.medium)).lineLimit(1).frame(minHeight: 20)
                        Text(guide.title).font(NuriTheme.font(index == 1 ? 22 : 24, bold: true, serif: true))
                            .lineLimit(2).minimumScaleFactor(0.82).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true).frame(height: coverTitleHeight, alignment: .center)
                    }.foregroundStyle(.white).padding(.leading, index == 1 ? 82 : 18).padding(.trailing, 16).padding(.bottom, 15)
                }
                .frame(width: 294, height: 280).clipShape(card).contentShape(card)
                .overlay(card.strokeBorder(.white.opacity(0.8), lineWidth: 0.7).allowsHitTesting(false))
                .shadow(color: ForYouColor.plum.opacity(0.06), radius: 7, y: 5)
        }.buttonStyle(.plain)
            .accessibilityHint(language.copy("Open source", "打开原文", "開啟原文"))
            .accessibilityIdentifier("push-public-card-\(index)")
    }

    private func todayCard(_ item: ForYouItem, index: Int, previous: Bool) -> some View {
        let podcast = filter == .podcasts && item.hasPodcast == true
        let gradient = cardGradient(index)
        let card = RoundedRectangle(cornerRadius: 24)
        let inset: CGFloat = index == 1 ? 82 : 18
        let saved = history.saved.contains { $0.reference.link().key == item.reference.link().key }
        return ZStack(alignment: .top) {
            Button {
                selected = ReaderRoute(item: item, listen: podcast, podcast: podcast,
                                       bundledReading: item.reference.editorial != nil, prior: previous)
            } label: {
                pickCover(item)
                    .overlay(gradient)
                    .overlay(alignment: .bottomLeading) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(caption(item, previous: previous)).font(NuriTheme.font(12).weight(.medium)).tracking(0.7).lineLimit(1)
                                .minimumScaleFactor(0.75).frame(minHeight: 20)
                            Text(item.title).font(NuriTheme.font(index == 1 ? 22 : 24, bold: true, serif: true))
                                .lineLimit(2).minimumScaleFactor(0.82).multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(height: coverTitleHeight, alignment: .center)
                        }.foregroundStyle(.white).padding(.leading, inset).padding(.trailing, 16).padding(.bottom, 15)
                    }
                    .frame(width: 294, height: 280).clipShape(card).contentShape(card)
            }
            .buttonStyle(.plain).accessibilityLabel(item.title)
#if !NURI_PUBLIC
            .accessibilityValue(item.eventSource != nil ? (eventText.text(item.eventSource, for: eventRequest)?.summary ?? item.summary ?? "") : "")
#endif
            .accessibilityIdentifier("push-today-item-\(index)")

            HStack(spacing: 0) {
                if item.isBundled || ((item.canListen || podcast) && service.aiAllowed) {
                    Button { selected = ReaderRoute(item: item, listen: true, podcast: podcast, prior: previous) } label: {
                        HStack(spacing: 5) {
                            if item.localPick?.isFilm == true {
                                Image(systemName: "play.fill").font(.system(size: 12))
                            } else {
                                Image("PushP01Listen").resizable().frame(width: 14.28, height: 13.68).frame(width: 16, height: 16)
                            }
                            Text(pillTitle(item, podcast: podcast)).font(NuriTheme.font(14).weight(.medium))
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(Color(red: 65/255, green: 44/255, blue: 57/255))
                        .frame(width: 84, height: 30)
                        .background(.white.opacity(0.81), in: Capsule())
                        .shadow(color: Color.black.opacity(0.12), radius: 7, y: 1)
                        .frame(height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("push-today-listen-\(index)")
                }
                Spacer(minLength: 0)
#if !NURI_PUBLIC
                Button { bookmark = item } label: {
                    Group {
                        if saved { NuriIcon(name: "bookmark.fill", size: 24).foregroundColor(NuriTheme.title) }
                        else { Image("PushP01Save").resizable().frame(width: 13.92, height: 18.72) }
                    }.frame(width: 40, height: 40).background(.white.opacity(0.82), in: Circle())
                        .shadow(color: ForYouColor.plum.opacity(0.07), radius: 7, y: 5)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(saved ? language.copy("Manage bookmark", "管理收藏", "管理收藏") : language.saved)
                    .accessibilityAddTraits(saved ? .isSelected : [])
                    .accessibilityIdentifier("push-today-bookmark-\(index)")
#endif
            }
            .padding(.leading, index == 1 ? 82 : 16).padding(.trailing, 10).padding(.top, 10)
        }
        .frame(width: 294, height: 280)
        .overlay(card.strokeBorder(.white.opacity(0.8), lineWidth: 0.7).allowsHitTesting(false))
        .shadow(color: ForYouColor.plum.opacity(0.06), radius: 7, y: 5)
    }

    private func topicRow(_ title: String, subtitle: String?, artwork: PushArtwork) -> some View {
        HStack(spacing: 14) {
            artwork
                .frame(width: 82, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(NuriTheme.font(18, bold: true))
                    .foregroundStyle(NuriTheme.ink).lineLimit(1)
                if let line = subtitle {
                    Text(line).font(NuriTheme.font(14)).foregroundStyle(NuriTheme.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image("PushP01Next").resizable().frame(width: 7.1, height: 12.6).frame(width: 20, height: 20)
        }
        .padding(.leading, 8).padding(.trailing, 10).frame(minHeight: 73)
        .background { RoundedRectangle(cornerRadius: 18).fill(Color.white.opacity(0.71))
                .shadow(color: ForYouColor.plum.opacity(0.05), radius: 7, y: 5) }
        .contentShape(Rectangle())
    }


    private func detail(_ route: ReaderRoute) -> some View {
        var page = ForYouDetail(
            userID: userID,
            item: route.item,
            service: service,
            openListening: route.listen,
            openPodcast: route.podcast,
            bundledReading: route.bundledReading,
            priorRecommendation: route.prior,
            today: visibleToday,
            onHistoryChanged: { history = ForYouHistory.read(userID: userID) },
            onExit: { selected = nil },
            onRead: {
                guard let card = route.homeCard, selected?.id == route.id else { return }
                remember([card.item])
                homeFocus = card
            },
            onUnauthorized: onUnauthorized
        )
#if !NURI_PUBLIC
        page.onEditionUnavailable = {
            guard selected?.id == route.id else { return }
            excludedEditions.insert(route.item.reference.playbackKey)
        }
        page.onVideoUnavailable = {
            guard selected?.id == route.id else { return }
            withdrawnVideoKeys.insert(route.item.reference.playbackKey)
            if homeFocus?.item.reference.sameEdition(as: route.item.reference) == true {
                homeFocus = nil
            }
            today.removeAll { $0.reference.sameEdition(as: route.item.reference) }
        }
        page.listTranslations = eventText
#endif
        return page
    }

    @MainActor private func refresh() async {
        let generation = UUID()
        loadID = generation
        checked = [:]
        remotePrevious = [:]
        learningIndexAvailable = false
        eventHistoryAllowed = false
        loading = true
        failed = false
        pending = [:]
        history = ForYouHistory.read(userID: userID)
#if NURI_PUBLIC
        let kinds: [ForYouKind] = service.aiAllowed ? [.dailyPost, .personalized, .dailyVideo] : []
#else
        let kinds: [ForYouKind] = service.aiAllowed ? ForYouKind.allCases : [.localActivity]
#endif
        let known = history.knownDeliveries
        await withTaskGroup(of: ForYouRefresh.self) { group in
            for kind in kinds {
                group.addTask { await service.fetch(kind) }
            }
            group.addTask {
                await service.delivered(excluding: known) { batch in
                    guard loadID == generation, !Task.isCancelled else { return }
                    remember(batch)
                }
            }
#if !NURI_PUBLIC
            group.addTask {
                do { return .feedback(try await PushFeedbackClient(token: service.token).all()) }
                catch AlphaAPIError.unauthorized { return .unauthorized }
                catch { return .feedback([]) } // Keep the user cache offline or against a legacy API.
            }
#endif
            for await result in group {
                guard loadID == generation, !Task.isCancelled else { return }
                switch result {
                case .cards(let kind, let items, let retry):
                    guard Calendar.current.startOfDay(for: .now) == feedDay else {
                        group.cancelAll()
                        checkDay()
                        return
                    }
                    // A pending response is not a withdrawal. Keep this day's
                    // last validated edition until a definitive response arrives.
                    if retry == nil || !items.isEmpty { replacePicks(kind, items) }
                    if let retry {
                        pending[kind] = PendingPick(generation: generation, seconds: retry)
                    }
                case .activitiesDisabled:
                    replacePicks(.localActivity, [])
                    eventHistoryAllowed = false
                case .feedback(let records):
                    history = ForYouHistory.read(userID: userID)
                    for record in records.reversed() { history.apply(record) }
                    history.persist(userID: userID)
                case .history(let items, _, let conversations):
                    remember(items, conversations: conversations)
                case .failed:
                    failed = true
                case .unauthorized:
                    group.cancelAll()
                    loadID = nil
                    pending = [:]
                    onUnauthorized()
                    return
                }
            }
        }
        guard loadID == generation, !Task.isCancelled else { return }
        loading = false
    }

    // A late response for a different category must not roll back a finished article.
    @MainActor private func replacePicks(_ kind: ForYouKind, _ items: [ForYouItem]) {
        var groups = Dictionary(grouping: today, by: { $0.reference.kind })
        // Compare before updating history. An old edition under a new row ID
        // must not acquire a fresh first-seen date on a refresh.
        let now = Date.now
        // Keep alternatives in memory until bookmark sync finishes. The shelf
        // can then choose the saved identity regardless of response order.
        if kind == .localActivity { eventHistoryAllowed = true }
        if kind == .personalized { learningIndexAvailable = true }
        groups[kind] = items
        today = ForYouKind.allCases.flatMap { groups[$0] ?? [] }
        let shown = history.freshPicks(today, at: now).filter { $0.reference.kind == kind }
        remember(shown.map { row in
            var copy = row
            copy.lastRecommendedAt = now
            return copy
        })
    }

    private func activePick(_ kind: ForYouKind) -> PendingPick? {
        scenePhase == .active ? pending[kind] : nil
    }

    // Recheck only a route which explicitly reported pending, never the whole feed.
    // Tie the work to this page, account, local day and refresh generation.
    @MainActor private func resumePick(_ kind: ForYouKind, _ request: PendingPick?) async {
        guard let request, service.aiAllowed, loadID == request.generation else { return }
        var delay = request.seconds
        var budget = 125
        while !Task.isCancelled && loadID == request.generation && pending[kind] == request {
            guard delay > 0, delay <= budget else { break }
            budget -= delay
            do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
            catch { return }
            guard !Task.isCancelled, loadID == request.generation, pending[kind] == request else { return }
            guard Calendar.current.startOfDay(for: .now) == feedDay else { checkDay(); return }
            let result = await service.fetch(kind)
            guard !Task.isCancelled, loadID == request.generation, pending[kind] == request else { return }
            guard Calendar.current.startOfDay(for: .now) == feedDay else { checkDay(); return }
            switch result {
            case .cards(let received, let items, let retry) where received == kind:
                if retry == nil || !items.isEmpty { replacePicks(kind, items) }
                guard let retry else { pending[kind] = nil; return }
                delay = retry
            case .unauthorized:
                loadID = nil
                pending = [:]
                onUnauthorized()
                return
            default:
                pending[kind] = nil
                failed = true
                return
            }
        }
        if !Task.isCancelled, loadID == request.generation, pending[kind] == request {
            pending[kind] = nil
            failed = true
        }
    }

    @MainActor private func remember(_ items: [ForYouItem], conversations: [String] = []) {
        guard !items.isEmpty || !conversations.isEmpty else { return }
        history = ForYouHistory.read(userID: userID)
        history.rememberConversations(conversations)
        if !items.isEmpty { history.remember(items) }
        history.persist(userID: userID)
    }

}

private struct ForYouDetail: View {
    let userID: String
    let item: ForYouItem
    let service: ForYouService
    var readOnly = false
    var openListening = false
    var openPodcast = false
    var bundledReading = false
    var priorRecommendation = false
    var today: [ForYouItem] = []
    var albumID: String? = nil
    var albumOldestFirst = false
    var onHistoryChanged: () -> Void = {}
    var onExit: (() -> Void)? = nil
    var onRead: () -> Void = {}
    var onVideoUnavailable: () -> Void = {}
    var onEditionUnavailable: () -> Void = {}
    let onUnauthorized: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var article: ForYouArticle?
    @State private var error: String?
    @State private var loading = true
    @State private var saved = false
    @State private var hidden = false
    private struct SourceSelection: Identifiable {
        let id = UUID()
        let links: [ForYouArticle.Source]
        var paragraph = false
    }
    @State private var selectedFigure: ForYouArticle.Figure?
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
    @State private var choosingAlbum = false
    @State private var openingOriginal = false
    @State private var playbackCheck: Task<Void, Never>?
    @State private var originalFailed = false
    @State private var captions: [String] = []
    private final class MotionClock { var deadline: TimeInterval = 0 }
    @State private var motion = MotionClock()
    @State private var savedTimestamp: Date?
    @State private var showLoadingExit = false
    @State private var jumpVisible = false
    @State private var editorFocused = false
    @State private var galleryIndex = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showGallery = false
    private enum GalleryPage {
        case remote(URL)
        case poster(UIImage)
    }
    @State private var gallery: [GalleryPage] = []
    @State private var resourceModalShown = false
    @State private var showingFeedback = false
    @State private var showingPlayer = false
    @State private var listeningAlbum: String?
    @State private var listeningMode: AlphaAPI.NarrationMode = .article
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
                if item.reference.kind == .localActivity || item.reference.template == "U7" {
                    readerBack
                }
                ProgressView().tint(ForYouColor.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { showLoadingExit = true }
                    .overlay(alignment: .topLeading) {
                        if item.reference.kind != .localActivity && item.reference.template != "U7" &&
                            (showLoadingExit || voiceOver) { readerExit }
                    }
                    .accessibilityAction(.escape) { exitReader() }
                    .onDisappear { showLoadingExit = false }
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("alpha-push-reader")
        .onDisappear { playbackCheck?.cancel(); playbackCheck = nil; openingOriginal = false }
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
            sourceSheet(selection.links, paragraph: selection.paragraph)
                .accessibilityAction(.escape) { activeSources = nil }
                .modifier(PushSheetSize(height: 399))
        }
        .sheet(item: $selectedFigure) { figure in
            if let article { ReadingGallery(article, selected: figure, language: language) { selectedFigure = nil } }
        }
        .sheet(isPresented: $showingFeedback) {
            reasonSheet.modifier(PushSheetSize(height: 220, expandsToMedium: true))
        }
        .fullScreenCover(isPresented: $showGallery, onDismiss: {
            gallery = []
            captions = []
            galleryIndex = 0
        }) { galleryScreen }
        .sheet(isPresented: $choosingAlbum) {
            PushShelfPicker(userID: userID, item: article?.item ?? item, service: service,
                            onUnauthorized: onUnauthorized) {
                reflect(ForYouHistory.read(userID: userID))
                onHistoryChanged()
            }
        }
        .fullScreenCover(isPresented: $showingPlayer) {
            if let article, article.item.canListen || (listeningMode == .podcast && article.item.hasPodcast == true) {
                ForYouNarrationPlayer(initial: article, initialMode: listeningMode, today: albumID == nil ? today : [article.item],
                                     userID: userID, service: service, albumID: listeningAlbum, albumOldestFirst: albumOldestFirst,
                                     onUnauthorized: onUnauthorized) {
                    reflect(ForYouHistory.read(userID: userID))
                    onHistoryChanged()
                    showingPlayer = false
                }
            }
        }
    }

    @MainActor private func listen(to article: ForYouArticle, mode: AlphaAPI.NarrationMode = .article) {
        guard article.narration(mode: mode, fallbackLocale: language.code) != nil else { return }
        listeningMode = mode
        // Resolve membership on each presentation. The user can move this item
        // while the reader remains open. Never substitute the old album's first track.
        listeningAlbum = nil
#if !NURI_PUBLIC
        if let albumID, ShelfStore.tracks(userID: userID, albumID: albumID, oldestFirst: albumOldestFirst)
            .contains(where: { $0.shelfKey == article.item.shelfKey }) {
            listeningAlbum = albumID
        }
#endif
        showingPlayer = true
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
        branchActive || activeSources != nil || selectedFigure != nil || showGallery || showingPlayer || showingFeedback || choosingAlbum || resourceModalShown
    }

    private var canDiscuss: Bool {
        service.aiAllowed && !readOnly && article?.allowsNewActions == true
    }

    private func reader(_ article: ForYouArticle) -> some View {
        VStack(spacing: 0) {
            if !article.isReading { readerBack }
            readerScroll(article)
        }
        .background {
            if article.isReading { NuriBackground() }
            else { ForYouBackdrop(asset: "PushUnifiedBackdrop") }
        }
    }

    private func readerScroll(_ article: ForYouArticle) -> some View {
        GeometryReader { viewport in
            ZStack(alignment: .top) {
                ScrollView {
                    VStack(spacing: 16) {
                        if article.isReading {
                            readerHeading(article).padding(.top, 64)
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
                                    NuriIcon(name: "chevron.right", size: 16)
                                }.font(NuriTheme.font()).lineSpacing(5).modifier(CardSurface())
                            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("continuePushBranch")
                        }
                        Color.clear.frame(height: max(100, dockHeight + 12))
                    }
                    .frame(width: max(0, viewport.size.width - NuriMetrics.pageInset * 2))
                    .padding(.horizontal, NuriMetrics.pageInset)
                    .padding(.top, article.isReading ? 0 : 8)
                    .background(ScrollActivityProbe(memory: readingMemory, readerTouch: readerTouchChanged) { event in
                        guard !covered else { return }
                        if atEnd != event.atEnd { atEnd = event.atEnd }
                        // Deceleration can extend an existing interaction but cannot start one.
                        if event.scrolling && jumpVisible {
                            motion.deadline = ProcessInfo.processInfo.systemUptime + 2
                        }
                    }.allowsHitTesting(false).accessibilityHidden(true))
                }
                .ignoresSafeArea(.container, edges: article.isReading ? .top : [])
                .accessibilityIdentifier("articleScroll")
                .modifier(InteractivePushKeyboard())
                .overlay(alignment: .bottomTrailing) {
                    ZStack { jumpControl }
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: jumpVisible)
                }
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
            .overlay(alignment: .top) {
                if article.isReading {
                    TopFade().frame(height: viewport.safeAreaInsets.top + 36)
                        .offset(y: -viewport.safeAreaInsets.top)
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if article.isReading && (jumpVisible || voiceOver) {
                        readerExit.transition(.move(edge: .top).combined(with: .opacity))
                    }
                }.animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: jumpVisible)
            }
            .accessibilityAction(.escape) { exitReader() }
            .onAppear {
                readingMemory.setSuspended(covered)
                if !covered { readingMemory.restore() }
                if !article.isReading { markScrollActivity() }
            }
            .onChange(of: covered) { obscured in
                readingMemory.setSuspended(obscured)
                touching = false
                jumpVisible = false
                if !obscured && !article.isReading { markScrollActivity() }
            }
            .onChange(of: editorFocused) { focused in
                if !focused && !covered {
                    readingMemory.restore()
                    if !article.isReading { markScrollActivity() }
                }
            }
            .onDisappear {
                readingMemory.setSuspended(true)
                touching = false
                jumpVisible = false
            }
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
                NuriIcon(name: "arrow.down", size: 16)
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

    private var readerExit: some View {
        Button(action: exitReader) {
            NuriIcon(name: "chevron.left", size: 18)
                .frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
                .background(GlassLens()).contentShape(Rectangle())
        }
        .buttonStyle(StableButtonStyle())
        .accessibilityLabel(language.copy("Back", "返回", "返回"))
        .accessibilityIdentifier("push-reader-back")
        .padding(.leading, NuriMetrics.pageInset).padding(.top, 8)
    }

    private func readerTouchChanged(_ down: Bool) {
        guard !covered else { return }
        if down { markScrollActivity(touching: true) }
        else if touching {
            touching = false
            motion.deadline = ProcessInfo.processInfo.systemUptime + 2
        }
    }

    private func markScrollActivity(touching: Bool = false) {
        if self.touching != touching { self.touching = touching }
        motion.deadline = ProcessInfo.processInfo.systemUptime + 2
        if !jumpVisible { jumpVisible = true }
    }

    private func readerDate(_ date: Date, dayOnly: Bool = false) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: language.code)
        format.calendar = Calendar(identifier: .gregorian)
        // A date-only response is a calendar label, independent of the device's time zone.
        if dayOnly { format.timeZone = TimeZone(secondsFromGMT: 0) }
        format.dateFormat = language.copy("MMM d, yyyy", "yyyy年M月d日", "yyyy年M月d日") + (dayOnly ? "" : " · HH:mm")
        return format.string(from: date)
    }

    private func readingLabel(_ article: ForYouArticle) -> String {
        let label: String
        if article.item.reference.kind == .dailyPost && article.item.reference.template != "U2" {
            label = language.copy("Quick read", "短读", "短讀")
        } else if article.item.reference.kind == .dailyVideo || article.item.reference.template == "U3" {
            label = language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀")
        } else {
            label = article.item.fullLength == true ? language.copy("In depth", "长文阅读", "長文閱讀")
                : article.item.displayLabel(language)
        }
        let minutes = article.readingMinutes ?? max(1, Int(ceil(Double(article.bodyText.count) / (language.code == "en" ? 1050 : 350))))
        return label + language.copy(" · About \(minutes) min", " · 约 \(minutes) 分钟", " · 約 \(minutes) 分鐘")
    }

    private func readerTimestamp(_ article: ForYouArticle) -> String {
        if let date = article.item.published { return readerDate(date) }
        if let date = article.item.recommendedAt {
            return language.copy("Recommended ", "推荐于 ", "推薦於 ") + readerDate(date)
        }
        if let day = article.item.publicationDay {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withFullDate]
            parser.timeZone = TimeZone(secondsFromGMT: 0)
            if let date = parser.date(from: day) { return readerDate(date, dayOnly: true) }
        }
        if let savedTimestamp {
            return language.copy("Saved ", "收藏于 ", "收藏於 ") + readerDate(savedTimestamp)
        }
        return "Nuri"
    }

    private func readerHeading(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(readerTimestamp(article)).font(NuriTheme.font(12))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("push-article-date")
                Spacer()
#if !NURI_PUBLIC
                if article.narration(mode: .podcast, fallbackLocale: language.code) != nil {
                    Button { listen(to: article, mode: .podcast) } label: {
                        Label(language.copy("Podcast", "听播客", "聽播客"), systemImage: "waveform")
                            .font(NuriTheme.font(12)).padding(.horizontal, 10)
                            .frame(minHeight: 32).background(.white.opacity(0.55), in: Capsule())
                            .frame(minHeight: NuriMetrics.hitSize).contentShape(Rectangle())
                    }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("push-article-podcast")
                }
#endif
                if article.item.canListen {
                    Button { listen(to: article) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "headphones")
                                .font(.system(size: 16, weight: .regular))
                                .symbolRenderingMode(.monochrome).foregroundStyle(NuriTheme.accent)
                                .frame(width: 16, height: 16).accessibilityHidden(true)
                            Text(language.copy("Listen", "听全文", "聽全文"))
                        }
                        .font(NuriTheme.font(12)).padding(.horizontal, NuriMetrics.pageInset)
                        .frame(minHeight: 32).background(.white.opacity(0.55), in: Capsule())
                        .frame(minHeight: NuriMetrics.hitSize).contentShape(Rectangle())
                    }
                    .buttonStyle(StableButtonStyle()).accessibilityIdentifier("push-article-listen")
                    .fixedSize()
                }
            }
            Text(article.item.title).font(NuriTheme.font(32, bold: true, serif: true))
                .foregroundColor(NuriTheme.title).fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(readingLabel(article)).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
        }
        .padding(.horizontal, NuriMetrics.cardInset).padding(.bottom, 12)
    }

    @ViewBuilder private func story(_ article: ForYouArticle) -> some View {
        if !article.isReading {
            LabResourceContent(article: article, language: language, showSources: presentSources,
                               openSource: openArticleLink, showPoster: openPoster,
                               presentationChanged: { resourceModalShown = $0 })
        } else if article.item.reference.kind == .dailyVideo || article.item.reference.template == "U3" {
            mediaGuide(article)
        } else {
            SourcedReadingBody(article: article, language: language,
                                short: article.item.reference.kind == .dailyPost && article.item.reference.template != "U2",
                                selectedFigure: $selectedFigure,
                                showSources: { activeSources = SourceSelection(links: $0, paragraph: $1) },
                                openArticleLink: openArticleLink,
                                poster: { images([$0], caption: article.item.title) })
        }
    }

    private func presentSources(_ links: [ForYouArticle.Source]) {
        if !links.isEmpty { activeSources = SourceSelection(links: links) }
    }

    private func openArticleLink(_ url: URL) {
        openURL(url)
        Task { await service.record(item.reference, event: "external_resource_click") }
    }

    private var guideLabel: some View {
        Text(language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀"))
            .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 32)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).font(NuriTheme.font()).lineSpacing(NuriMetrics.readerBodySpacing).fixedSize(horizontal: false, vertical: true)
    }

    @ScaledMetric(relativeTo: .body) private var episodeColumnWidth: CGFloat = 144

    private func mediaGuide(_ article: ForYouArticle) -> some View {
        let video = article.item.reference.kind == .dailyVideo
        return VStack(alignment: .leading, spacing: 20) {
            guideLabel
            VStack(alignment: .leading, spacing: 16) {
                if video {
                    Button { openOriginal(article) } label: {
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
                        .padding(.horizontal, -NuriMetrics.nestedCardInset)
                        .padding(.top, -NuriMetrics.nestedCardInset)
                        .disabled(article.originalURL == nil || openingOriginal)
                        .accessibilityIdentifier("openOriginalCover")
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
                                    .frame(idealWidth: episodeColumnWidth, maxWidth: .infinity, alignment: .leading)
                            }
                            stackedPodcast(article)
                        }
                    } else {
                        stackedPodcast(article)
                    }
                }
                Button { openOriginal(article) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill").font(.system(size: 16))
                        Text(mediaActionTitle(article))
                    }.font(NuriTheme.font(16)).lineSpacing(NuriMetrics.readerBodySpacing).foregroundColor(.white)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: NuriMetrics.primaryButtonHeight)
                        .background(NuriTheme.accent, in: RoundedRectangle(cornerRadius: NuriMetrics.primaryButtonRadius))
                }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("openOriginalMedia")
                    .disabled(article.originalURL == nil || openingOriginal)
                if article.originalURL == nil || originalFailed {
                    Text(article.originalURL == nil
                         ? language.copy("Source unavailable", "来源暂不可用", "來源暫時無法使用")
                         : language.copy("Could not open the link. Try again.", "暂时无法打开链接，请重试。", "暫時無法打開連結，請重試。"))
                        .font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                }
            }.padding(NuriMetrics.nestedCardInset).frame(maxWidth: .infinity, alignment: .leading)
                .background(.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 24))
                .clipShape(RoundedRectangle(cornerRadius: 24))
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

    private func stackedPodcast(_ article: ForYouArticle) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            podcastArtwork(article).aspectRatio(1, contentMode: .fit)
            mediaMetadata(article)
        }
    }

    private func podcastArtwork(_ article: ForYouArticle) -> some View {
        let link = article.links.first
        let name = link?.publisher ?? link?.title?.split(separator: "\n").first.map(String.init) ?? article.item.title
        return PushArtwork(primary: link?.thumbnail ?? article.item.image, page: article.item.previewPage,
                           purpose: .cover, edition: article.item.reference.edition, podcastName: name,
                           podcastHost: article.item.source == name ? nil : article.item.source)
            .clipShape(RoundedRectangle(cornerRadius: 16))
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
                    Text(episode).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.readerCaptionSpacing)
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
                    Text(source).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.readerCaptionSpacing).foregroundColor(NuriTheme.secondary)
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

    @MainActor private func openOriginal(_ current: ForYouArticle) {
        guard !openingOriginal, let url = current.originalURL else { return }
        openingOriginal = true
        originalFailed = false
        playbackCheck = Task { @MainActor in
            if current.item.reference.kind == .dailyVideo {
                do {
                    let valid = try await service.confirmOriginal(current)
                    guard !Task.isCancelled else { return }
                    if !valid {
                        openingOriginal = false
                        markVideoUnavailable()
                        return
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    openingOriginal = false
                    if case AlphaAPIError.unauthorized = error { onUnauthorized() }
                    else { originalFailed = true }
                    return
                }
            }
            guard !Task.isCancelled else { return }
            openURL(url) { accepted in
                openingOriginal = false
                originalFailed = !accepted
                if accepted {
                    Task { await service.record(current.item.reference, event: "external_resource_click") }
                }
            }
        }
    }

    @MainActor private func markVideoUnavailable() {
        onVideoUnavailable()
        article = nil
        error = language.copy("This video is unavailable.", "这条视频暂不可用。", "這則影片暫時無法播放。")
    }

    private func mediaImage(_ url: URL?, radius: CGFloat, fit: Bool = false) -> some View {
        PushArtwork(primary: url, page: fit ? nil : article?.item.previewPage, purpose: .cover, edition: article?.item.reference.edition, fit: fit)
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
        gallery = pages.map(GalleryPage.remote)
        captions = pages.map { article?.imageCaptions[$0] ?? labels[$0] ?? article?.item.title ?? title }
        galleryIndex = pages.firstIndex(of: images[0]) ?? 0
        showGallery = true
    }

    private func openPoster(_ image: UIImage) {
        guard let article, article.sourceAvailable else { return }
        let extras = article.resourceImages.filter { $0 != article.item.image }
        gallery = [.poster(image)] + extras.map(GalleryPage.remote)
        captions = [article.item.image.flatMap { article.imageCaptions[$0] } ?? article.item.title]
            + extras.map { article.imageCaptions[$0] ?? article.item.title }
        galleryIndex = 0
        showGallery = true
    }

    @ViewBuilder private func galleryPage(_ page: GalleryPage) -> some View {
        switch page {
        case .remote(let url):
            mediaImage(url, radius: 24, fit: true)
        case .poster(let image):
            Image(uiImage: image).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 24))
        }
    }

    private func images(_ urls: [URL], caption: String, stack: Bool = false, chapter: Bool = false) -> some View {
        Button { openGallery(urls, caption) } label: {
            if stack {
                GeometryReader { geometry in
                    ZStack(alignment: .bottomTrailing) {
                        ForEach((0..<min(urls.count, 3)).reversed(), id: \.self) { index in
                            mediaImage(urls[index], radius: 16)
                                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white, lineWidth: 3))
                                .frame(width: max(0, geometry.size.width - 30), height: 146)
                                .rotationEffect(.degrees(index == 0 ? -2 : Double(index * 3)))
                                .offset(x: CGFloat(index * 10) - 24, y: CGFloat(index * 5) - 14)
                                .shadow(color: NuriTheme.ink.opacity(0.1), radius: 4, y: 3)
                        }
                        HStack(spacing: 4) {
                            Text(language.copy("\(urls.count) photos", "\(urls.count) 张", "\(urls.count) 張")).font(NuriTheme.font(12))
                            NuriIcon(name: "chevron.right", size: 16)
                        }.padding(.horizontal, 10).frame(height: 30).background(.white.opacity(0.95), in: Capsule())
                    }.frame(width: geometry.size.width, height: geometry.size.height)
                }.frame(height: 170).contentShape(Rectangle())
            } else if chapter {
                mediaImage(urls.first, radius: 20).aspectRatio(1.5, contentMode: .fit).contentShape(Rectangle())
            } else {
                mediaImage(urls.first, radius: 24).frame(height: 251).contentShape(Rectangle())
            }
        }.buttonStyle(StableButtonStyle()).accessibilityLabel(caption).accessibilityIdentifier("openGallery")
    }

    private var galleryScreen: some View {
        Group {
            if #available(iOS 16.0, *) {
                NavigationStack { galleryContent }
            } else {
                NavigationView { galleryContent }.navigationViewStyle(.stack)
            }
        }
        .tint(NuriTheme.accent)
        .accessibilityAction(.escape) { showGallery = false }
    }

    private var galleryContent: some View {
        VStack(spacing: 20) {
            TabView(selection: $galleryIndex) {
                ForEach(gallery.indices, id: \.self) { index in
                    galleryPage(gallery[index])
                        .aspectRatio(1.5, contentMode: .fit)
                        .saturation(article?.item.hasEnded() == true ? 0 : 1)
                        .padding(20).tag(index)
                        .accessibilityLabel(captions.indices.contains(index) ? captions[index] : "")
                }
            }.tabViewStyle(.page(indexDisplayMode: .never)).accessibilityIdentifier("gallery")
            // Reserve the longest caption so paging never moves the controls.
            ZStack {
                ForEach(captions.indices, id: \.self) { index in
                    Text(captions[index]).hidden().accessibilityHidden(true)
                }
                if captions.indices.contains(galleryIndex) { Text(captions[galleryIndex]) }
            }.font(NuriTheme.font(20, bold: true)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 20)
            HStack(spacing: 36) {
                Button { withAnimation { galleryIndex = max(0, galleryIndex - 1) } } label: {
                    NuriIcon(name: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
                }.disabled(galleryIndex == 0).accessibilityLabel(language.copy("Previous", "上一张", "上一張"))
                Text("\(galleryIndex + 1) / \(gallery.count)").monospacedDigit().accessibilityIdentifier("imageCounter")
                Button { withAnimation { galleryIndex = min(gallery.count - 1, galleryIndex + 1) } } label: {
                    NuriIcon(name: "chevron.right").frame(width: 44, height: 44).contentShape(Rectangle())
                }.disabled(galleryIndex >= gallery.count - 1).accessibilityLabel(language.copy("Next", "下一张", "下一張"))
            }.padding(.bottom, 40)
        }
        .background(Color(red: 1, green: 0.98, blue: 0.95).ignoresSafeArea())
        .foregroundColor(NuriTheme.ink)
        .navigationTitle(article?.eventInfo != nil ? language.copy("Event images", "活动配图", "活動配圖") :
                         article?.recallInfo != nil ? language.copy("Product images", "产品配图", "產品配圖") :
                         language.copy("Article images", "文章配图", "文章配圖"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(language.copy("Close", "关闭", "關閉")) { showGallery = false }
                    .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.readerCaptionSpacing)
                    .frame(minHeight: NuriMetrics.hitSize).accessibilityIdentifier("closeGallery")
            }
        }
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
                           ? language.copy("Edit saved post", "更改收藏", "變更收藏") : language.saved) {
                    choosingAlbum = true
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
        // Only the reader uses the Lab's 16-point footer glyphs. Preserve the 44-point target.
        Button(action: action) {
            NuriIcon(name: icon, size: 16)
                .frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize).contentShape(Rectangle())
        }.buttonStyle(StableButtonStyle())
    }

    private func sourceSheet(_ links: [ForYouArticle.Source], paragraph: Bool) -> some View {
        ReaderSourcesSheet(links: links, reference: item.reference, service: service,
                           reading: article?.orderedReading == true, paragraph: paragraph) { activeSources = nil }
    }

    @MainActor private func reflect(_ history: ForYouHistory) {
        saved = history.saved.contains { $0.shelfKey == item.shelfKey }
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
        let link = (article?.item ?? item).reference.link(language.code)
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
        saved = history.saved.contains { $0.shelfKey == item.shelfKey }
        hidden = history.isHidden(item.id) || history.disliked?.contains(item.id) == true
        reasons = history.reasonSets?[item.id] ?? []
        defer { if !Task.isCancelled { loading = false } }
        do {
            var next: ForYouArticle?
            if bundledReading, let topic = item.reference.editorial, item.reference.edition == nil {
                // These first-paint cards come from the bundled public index.
                // Open its matching text even before connectivity returns.
                next = topic.edition(language)
            } else {
                next = try await service.detail(item.reference)
            }
            guard !Task.isCancelled else { return }
            if next?.isReading == true, next?.item.published == nil {
                var matches = [item]
#if !NURI_PUBLIC
                matches += (history.deliveries ?? []).filter { $0.deliveryID != nil && $0.shelfKey == item.shelfKey }
                savedTimestamp = history.shelf?.savedAt[item.shelfKey]
#endif
                matches += (history.recent + history.saved).filter { $0.id == item.id }
                next?.item.resolveReaderDates(from: matches)
            }
            // Availability can change between the read-only lookup and this tap.
            // Do not play, record or leave a dead end for a withdrawn recommendation.
            let unavailable = next == nil || next?.sourceAvailable == false || next?.item.hasEnded() == true
                || (openPodcast && next?.item.hasPodcast != true)
            if unavailable {
                onEditionUnavailable()
                if priorRecommendation {
                    exitReader()
                    return
                }
            }
            article = next
            if next == nil, item.reference.kind == .dailyVideo { markVideoUnavailable() }
            if let next, next.item.activityEnd != nil {
                // Backfill only the timing on pre-upgrade rows. Keep their ordering and cover.
                var latest = ForYouHistory.read(userID: userID)
                latest.updateActivityTime(from: next.item)
                latest.persist(userID: userID)
                onHistoryChanged()
            }
            if let next, !unavailable, !recordedOpen {
                recordedOpen = true
                onRead()
                if openPodcast { listen(to: next, mode: .podcast) }
                else if openListening && next.item.canListen { listen(to: next) }
                Task { await service.record(next.item.reference, event: "card_open") }
            }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
            return
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if priorRecommendation {
                onEditionUnavailable()
                exitReader()
                return
            } else if case AlphaAPIError.http(let status, _) = error, [403, 404, 409, 410].contains(status) {
                onEditionUnavailable()
            }
            if item.reference.kind == .dailyVideo,
               case AlphaAPIError.http(let status, _) = error, [404, 409, 410].contains(status) {
                markVideoUnavailable()
            } else if item.reference.kind == .localActivity,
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
            content.presentationDetents([.height(height), expandsToMedium ? .medium : .large]).presentationDragIndicator(.visible)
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

struct ForYouBackdrop: View {
    var asset: String = "AlphaPushBackdrop"
    var body: some View {
        GeometryReader { geometry in
            Image(decorative: asset)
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
        PushArtwork(primary: item.shelfImage, page: item.previewPage, purpose: item.artworkPurpose, edition: item.reference.edition, sessionCover: item.sessionCover, expiresAt: item.coverExpiry, fallbackAsset: item.presentationCover)
            .saturation(item.hasEnded() ? 0 : 1)
    }
}

enum ForYouColor {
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
    var publicTopic: Bool?
    var edition: PushEdition?

    func sameEdition(as other: Self) -> Bool {
        stableID == other.stableID && contentSetID == other.contentSetID &&
            publicTopic == other.publicTopic && edition == other.edition
    }

    var playbackKey: String {
        [stableID, contentSetID ?? "", edition?.cacheKey ?? ""].joined(separator: "|")
    }

    var editorial: PushEditorialTopic? {
        guard publicTopic == true, kind == .personalized, template == "U2",
              recommendationID == nil, sessionID == nil, contextDate == nil,
              category == nil, contentSetID == nil, feedRequestID == nil else { return nil }
        return PushEditorialTopic.library.first { $0.id == itemID }
    }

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
        case .dailyPost:
            return template == "U2" ? language.copy("Deep read", "深度图文", "深度圖文")
                : language.copy("Quick tips", "快速短读", "快速短讀")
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
                        locale: locale, feed_request_id: feedRequestID, template: template,
                        content_id: edition?.id, content_version: edition?.version)
    }
}

private extension PushContentLink {
    var reference: ForYouReference? {
        guard validEdition, let type = ForYouKind(rawValue: kind), ForYouReference.validID(item_id) else { return nil }
        // Feedback only carries the standard content key, not our local flag.
        // Never demote a scoped recommendation to an anonymous library lookup.
        if type == .personalized, template == nil || template == "U2",
           recommendation_id == nil, content_category == nil, prepared_content_set_id == nil,
           feed_request_id == nil, PushEditorialTopic.library.contains(where: { $0.id == item_id }) {
            return ForYouReference(kind: type, itemID: item_id, template: "U2", publicTopic: true, edition: edition)
        }
        return ForYouReference(kind: type, itemID: item_id, template: template,
                               recommendationID: ForYouReference.optionalID(recommendation_id),
                               category: content_category, contentSetID: ForYouReference.optionalID(prepared_content_set_id),
                               feedRequestID: ForYouReference.optionalID(feed_request_id), edition: edition)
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
    var fullLength: Bool?
    var topicSelected: Bool?
    var topicTitle: String?
    var topicQuestion: String?
    var image: URL?
    var source: String?
    var published: Date?
    var publicationDay: String?
    // Before 1172, a day without a time was cached as a local midnight.
    var hasPublicationTime: Bool?
    var recommendedAt: Date?
    var contentLanguage: String?
    var hasNarration: Bool?
    var hasPodcast: Bool?
    // On-device suggestions are never addresses on the server or history entries.
    var localPick: PushLocalPick?
    var p01Reading: P01Reading?
    // Populated only after matching and verifying the complete legacy passage.
    // Excluded from CodingKeys so a new rendition must prove the match again.
    var exactIllustration: String?
    var seenAt: Date = .now
    var deliveryID: String?
    var contentFingerprint: String?
    var lastRecommendedAt: Date?
    // Never persist private cover bytes, or place them in the public URL cache.
    var sessionCover: Data?
    // Only the current reader response can authorize a dated image. A bookmark
    // must resolve the edition again, never persist its temporary image URL.
    var licensedCover: URL?
    var coverExpiry: Date?
    var shelfImage: URL? { licensedCover ?? image }

    // Do not use citation URLs as photo sources or write them into the saved list.
    var readingSources: Set<String>?
    var displaySources: Set<String> {
        var keys = readingSources ?? []
        if let previewPage { keys.insert(Self.sourceKey(previewPage)) }
        return keys
    }
    static func sourceKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        if let query = parts.percentEncodedQuery {
            let retained = query.split(separator: "&").filter { pair in
                let name = pair.prefix(while: { $0 != "=" }).lowercased()
                return !name.hasPrefix("utm_") && !["fbclid", "gclid", "msclkid"].contains(name)
            }
            parts.percentEncodedQuery = retained.isEmpty ? nil : retained.joined(separator: "&")
        }
        if parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.string ?? url.absoluteString
    }
    private enum CodingKeys: String, CodingKey {
        case reference, title, summary, fullLength, topicSelected, topicTitle, topicQuestion, image, source, published
        case publicationDay, hasPublicationTime, recommendedAt, contentLanguage, hasNarration, hasPodcast, seenAt
        case localPick, p01Reading
        case deliveryID, contentFingerprint, lastRecommendedAt, previewPage, activityEnd, endedByServer
#if !NURI_PUBLIC
        case eventSource, shelfMinutes
#endif
    }
    var historyRowID: String { deliveryID.map { "delivery:" + $0 } ?? id }
    var previewPage: URL?
    var activityEnd: Date?
    var endedByServer: Bool?
#if !NURI_PUBLIC
    var eventSource: AlphaEventTranslations.Source?
    var shelfMinutes: Int?
#endif
    func hasEnded(at date: Date = .now) -> Bool {
        reference.kind == .localActivity && (endedByServer == true || (activityEnd.map { date >= $0 } ?? false))
    }
    func displayLabel(_ language: ForYouLanguage) -> String {
        if reference.template == "U2" || (reference.kind == .personalized && reference.template == nil) {
            return fullLength == true ? language.copy("Deep read", "深度图文", "深度圖文")
                : language.copy("Reading guide", "图文导读", "圖文導讀")
        }
        return reference.label(language)
    }

    var artworkPurpose: PushMediaPurpose { reference.kind == .localActivity ? .event : .cover }
    var id: String { reference.stableID }
    // Candidates are already scoped to this signed-in account and this content.
    // Preserve a civil day across time zone changes and never borrow a time from another day.
    mutating func resolveReaderDates(from matches: [ForYouItem]) {
        guard published == nil else { return }
        let calendar = Calendar(identifier: .gregorian)
        func isLegacyDay(_ row: ForYouItem) -> Bool {
            guard row.hasPublicationTime == nil, let date = row.published else { return false }
            return calendar.startOfDay(for: date) == date
        }
        let local = ISO8601DateFormatter()
        local.formatOptions = [.withFullDate]
        local.timeZone = .current
        if publicationDay == nil, let first = matches.first(where: { $0.publicationDay != nil || $0.published != nil }) {
            publicationDay = first.publicationDay
            if isLegacyDay(first), let date = first.published { publicationDay = local.string(from: date) }
        }
        let day = publicationDay
        func sameDay(_ date: Date) -> Bool { day == nil || local.string(from: date) == day }
        let exact = matches.lazy.filter { !isLegacyDay($0) }.compactMap(\.published).first(where: sameDay)
        // A local open is never a timestamp. Delivery rows derive seenAt from sent_at.
        let sent = matches.lazy.filter { $0.deliveryID != nil }.map(\.seenAt).first(where: sameDay)
        published = exact ?? sent
        if published != nil { hasPublicationTime = true }
        if let date = recommendedAt, !sameDay(date) { recommendedAt = nil }
        if recommendedAt == nil { recommendedAt = matches.lazy.compactMap(\.recommendedAt).first(where: sameDay) }
    }

    var canListen: Bool {
        reference.kind != .localActivity && reference.template != "U7" &&
            (summary?.isEmpty == false || hasNarration == true)
    }
}

// Presentation identity is separate from the exact server link used by
// feedback, deep links and albums. Never collapse on the headline or publisher.
private extension ForYouItem {
    static func fingerprint(reference: ForYouReference, sourceURL: URL?, summary: String?, body: String) -> String? {
        guard reference.kind != .localActivity, reference.template != "U7" else { return nil }
        func normalize(_ value: String) -> String {
            let folded = value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            return folded.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || "+-./%".unicodeScalars.contains($0)
            }.map(String.init).joined().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        func digest(_ text: String) -> String {
            Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        }
        let prose = normalize(body)
        // The same full text may be republished under a different title or ID.
        if prose.count >= 32 { return digest("text|" + prose) }
        var origin = reference.kind.rawValue + ":" + reference.itemID
        if let url = sourceURL, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let host = parts.host?.lowercased() {
            parts.host = host
            parts.fragment = nil
            let params = (parts.queryItems ?? []).filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && !["gclid", "fbclid"].contains(name)
            }.sorted { $0.name < $1.name }
            parts.queryItems = params.isEmpty ? nil : params
            if parts.path.count > 1 || !params.isEmpty { origin = parts.string ?? origin }
        }
        let synopsis = normalize(summary ?? "")
        guard !prose.isEmpty || synopsis.count >= 8 || reference.kind == .dailyVideo else { return nil }
        return digest("source|\(origin)|\(prose)|\(synopsis)")
    }
}

private struct ForYouHistory: Codable {
    static let pageSize = 12
    // Some older care alerts also point to a real post. Only cache an
    // explicit non-article response, never a timeout or a missing detail.
    var conversationOnly: [String]?

    mutating func rememberConversations(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var seen = Set<String>()
        conversationOnly = Array((ids + (conversationOnly ?? [])).filter { seen.insert($0).inserted }.prefix(100))
    }

    var knownDeliveries: Set<String> {
#if !NURI_PUBLIC
        Set((deliveries ?? []).compactMap(\.deliveryID)).union(conversationOnly ?? [])
#else
        []
#endif
    }

    // Keep stable lane order. If equivalent cards coexist, show the one whose
    // exact reference is already saved. Never redirect a write to a different ID.
    func picks(_ items: [ForYouItem], at now: Date) -> [ForYouItem] {
        let bookmarks = Set(saved.map { $0.reference.link().key })
        var visible: [ForYouItem] = []
        var seen = Set<String>(), slots = [String: Int]()
        for item in items where !isHidden(item.id) && !item.hasEnded(at: now) && seen.insert(item.id).inserted {
            let key = item.contentFingerprint ?? item.id
            if let index = slots[key] {
                if bookmarks.contains(item.reference.link().key),
                   !bookmarks.contains(visible[index].reference.link().key) { visible[index] = item }
            } else {
                slots[key] = visible.count
                visible.append(item)
            }
        }
        return visible
    }

    // Only the live shelf is suppressed. The original delivery, bookmarks,
    // explicitly opened items, safety notices and dated events remain accessible.
    func freshPicks(_ items: [ForYouItem], at now: Date) -> [ForYouItem] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let cutoff = calendar.date(byAdding: .day, value: -14, to: start) ?? start
        var past = recent
#if !NURI_PUBLIC
        past += deliveries ?? []
#endif
        let previous = past.filter {
            let date = $0.lastRecommendedAt ?? $0.seenAt
            return date >= cutoff && date < start
        }
        let repeats = Set(previous.compactMap(\.contentFingerprint))
        // A delivered notification can have just a synopsis. Its exact edition
        // still identifies the matching article without any title heuristics.
        let versions = Set(previous.compactMap { $0.reference.edition })
        return picks(items.filter { row in
            if row.reference.kind == .localActivity || row.reference.template == "U7" { return true }
            guard disliked?.contains(row.id) != true else { return false }
            if let edition = row.reference.edition, versions.contains(edition) { return false }
            return !repeats.contains(row.contentFingerprint ?? "")
        }, at: now)
    }

    func recommendations(excluding current: [ForYouItem], now: Date, calendar: Calendar = .current) -> [ForYouItem] {
        var rows: [ForYouItem] = []
#if !NURI_PUBLIC
        rows = deliveries ?? []
#endif
        // The delivery log is authoritative. The first-seen cache fills gaps
        // but is never itself proof that an alert was sent.
        let sources = current + rows
        let ids = Set(sources.map(\.id)), keys = Set(sources.compactMap(\.contentFingerprint))
        rows += recent.filter { item in
            item.deliveryID == nil && !ids.contains(item.id) && !isHidden(item.id) &&
            !(item.contentFingerprint.map(keys.contains) ?? false)
        }
        // A notification may refer to the base article without a lane ID.
        // Exclude this alias only on the same day and with the same synopsis.
        let eligible = rows.filter { item in
            if isHidden(item.id) { return false }
            guard item.reference.kind == .personalized, item.reference.recommendationID == nil,
                  item.reference.category == nil, let summary = item.summary, !summary.isEmpty,
                  calendar.isDate(item.seenAt, inSameDayAs: now) else { return true }
            return !current.contains { $0.reference.kind == .personalized &&
                $0.reference.itemID == item.reference.itemID && $0.summary == summary }
        }
        return Self.distinctDays(eligible, excluding: current, now: now, calendar: calendar)
    }

    static func distinctDays(_ items: [ForYouItem], excluding current: [ForYouItem] = [],
                             now: Date = .now, calendar: Calendar = .current) -> [ForYouItem] {
        let day = calendar.startOfDay(for: now)
        var ids = [day: Set(current.map(\.id))]
        var content = [day: Set(current.compactMap(\.contentFingerprint))]
        return items.sorted {
            $0.seenAt == $1.seenAt ? $0.historyRowID < $1.historyRowID : $0.seenAt > $1.seenAt
        }.filter { item in
            let date = calendar.startOfDay(for: item.seenAt)
            guard ids[date, default: []].insert(item.id).inserted else { return false }
            guard let key = item.contentFingerprint else { return true }
            return content[date, default: []].insert(key).inserted
        }
    }

    var recent: [ForYouItem] = []
    var saved: [ForYouItem] = []
    var hiddenKeys: [String]?
    var disliked: Set<String>?
    var revisions: [String: Int]?
    var reasonSets: [String: Set<String>]?
#if !NURI_PUBLIC
    // Only an explicit save places an offline pick on this account’s shelf.
    // It can never appear in deliveries or create a server feedback record.
    mutating func setBundled(_ item: ForYouItem, album: String?) {
        guard item.isBundled else { return }
        let key = item.shelfKey
        var metadata = shelf ?? ShelfMetadata()
        if let album {
            guard metadata.contains(album) else { return }
            if !saved.contains(where: { $0.shelfKey == key }) { saved.insert(item, at: 0) }
            if metadata.savedAt[key] == nil { metadata.savedAt[key] = .now }
            metadata.membership[key] = album
        } else {
            saved.removeAll { $0.shelfKey == key }
            metadata.clear(key)
        }
        shelf = metadata
    }

    // Old v1 rows decode without these optional fields. Never infer a delivery
    // or a bookmark time from a card fetch, article opening or migration.
    var shelf: ShelfMetadata?
    var deliveries: [ForYouItem]?
#endif

    mutating func apply(_ record: PushFeedbackRecord, known: ForYouItem? = nil) {
        let key = record.link.key
        guard let ref = record.link.reference, (revisions?[key] ?? -1) <= record.revision else { return }
        if revisions == nil { revisions = [:] }
        if disliked == nil { disliked = [] }
        if reasonSets == nil { reasonSets = [:] }
        revisions?[key] = record.revision
        var available = [known].compactMap { $0 } + saved + recent
#if !NURI_PUBLIC
        available += deliveries ?? []
#endif
        let candidate = available.first { $0.reference.link().key == key && $0.reference.sameEdition(as: ref) }
        let item = candidate ?? ForYouItem(reference: ref, title: record.title ?? ref.label(ForYouLanguage(AlphaLanguage.serverCode)))
        hiddenKeys?.removeAll { $0 == item.id }
        let prior = saved.firstIndex { $0.reference.link().key == key }
        saved.removeAll { $0.reference.link().key == key }
        if record.saved {
            saved.insert(item, at: min(prior ?? 0, saved.count))
        } else {
#if !NURI_PUBLIC
            shelf?.clear(key)
#endif
        }
        if record.disliked { disliked?.insert(item.id); reasonSets?[item.id] = record.reasons }
        else { disliked?.remove(item.id); reasonSets?[item.id] = nil }
    }

    func isHidden(_ id: String) -> Bool { hiddenKeys?.contains(id) == true }

    static func read(userID: String) -> Self {
        guard ForYouReference.validID(userID),
              let data = UserDefaults.standard.data(forKey: "nuri.swiftAlpha.push.history.v1.\(userID)"),
              var history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
#if !NURI_PUBLIC
        let legacy = history.recent.filter { $0.deliveryID != nil }
        if !legacy.isEmpty {
            history.rememberDeliveries(legacy)
            history.recent.removeAll { $0.deliveryID != nil }
        }
        let pruned = history.pruneDeliveries()
        if (pruned || !legacy.isEmpty) && Thread.isMainThread { history.persist(userID: userID) }
#endif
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
#if !NURI_PUBLIC
        if items.contains(where: { $0.deliveryID != nil }) {
            rememberDeliveries(items)
            if items.allSatisfy({ $0.deliveryID != nil }) { return }
        }
#endif
        var previous = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for var item in items.reversed() where !isHidden(item.id) && item.deliveryID == nil {
            if let existing = previous[item.id], existing.reference.sameEdition(as: item.reference) {
                let sameText = item.contentFingerprint != nil && item.contentFingerprint == existing.contentFingerprint
                if sameText || item.reference.edition != nil {
                    item.lastRecommendedAt = item.lastRecommendedAt ?? existing.lastRecommendedAt
                    if item.image == nil { item.image = existing.image }
                    if item.summary == nil { item.summary = existing.summary }
                    if item.source == nil { item.source = existing.source }
                    item.fullLength = item.fullLength ?? existing.fullLength
#if !NURI_PUBLIC
                    item.shelfMinutes = item.shelfMinutes ?? existing.shelfMinutes
#endif
                }
                if sameText && item.title == existing.title {
                    // A refresh can advance generated_at, but must not move a dated story to another day.
                    if item.publicationDay == nil { item.recommendedAt = existing.recommendedAt ?? item.recommendedAt }
                    item.resolveReaderDates(from: [existing])
                }
                if item.contentFingerprint == nil && item.summary != nil && item.summary == existing.summary
                    && item.title == existing.title {
                    item.contentFingerprint = existing.contentFingerprint
                }
                if existing.deliveryID == nil && (sameText || item.reference.edition != nil) {
                    item.seenAt = min(item.seenAt, existing.seenAt)
                }
            }
            if item.activityEnd != nil { updateActivityTime(from: item) }
            previous[item.id] = item
        }
        recent = Array(Self.distinctDays(previous.values.filter { $0.deliveryID == nil }).prefix(100))
    }

}

private struct ForYouArticle: Sendable {
    struct Section: Sendable {
        var title: String?
        let body: String
        var links: [Source] = []
        var images: [URL] = []
        var blockID: String?
        var citationCaption: String?
        var sectionID: String?
        var role: String?
        var figures: [Figure] = []
    }
    struct Figure: Sendable, Identifiable {
        let id: String
        let url: URL
        let alt: String
        let caption: String?
        let crop: CGRect?
        let cover: Bool
        var required = false
        var edition: PushEdition?
        var expiresAt: Date?
        var privateRow: String?
        var sessionImage: Data?
        var chapter = false
        // An intro may double as the feed cover. Its inline frame still
        // follows the article illustration dimensions, not the carousel.
        var inlineAspectRatio: CGFloat {
            if let name = bundledPhoto {
                switch name {
                case "ExplainReach", "ExplainEcho", "ExplainPoint", "ExplainWait", "ExplainRead", "ExplainMoon",
                     "ExplainPath", "ExplainCorner", "ExplainCabinet", "ExplainWindow", "ExplainGate", "ExplainOutlet":
                    return 758.0 / 331
                case "ExplainPinwheel", "ExplainBlow", "ExplainPark", "ExplainSide": return 1.5
                default: return 1
                }
            }
            if chapter || (cover && privateRow != nil) { return 338.0 / 251 }
            return cover ? 1.75 : 1.5
        }
        var creditURL: URL?
        var designatedCover = false
        var bundledPhoto: String?
        var galleryDescription: String {
            guard let caption, !caption.isEmpty else { return alt }
            if alt.isEmpty || caption == alt || caption.hasPrefix(alt + " · ") { return caption }
            return alt + "\n" + caption
        }
    }
    struct Source: Sendable {
        let title: String?
        let url: URL
        var publisher: String?
        var thumbnail: URL?
        var kind: String?
        var label: String?
        var author: String?
        var target: URL?
        var notes: [String] = []
    }

    var item: ForYouItem
    var sections: [Section] = []
    var venue: PushVenue?
    var eventInfo: LabEventInfo?
    var recallInfo: LabRecallInfo?
    var links: [Source] = []
    var sourceAvailable = true
    var allowsNewActions: Bool { sourceAvailable && !item.hasEnded() }
    var originalURL: URL?
    var mediaSeconds: Int?
    var readingMinutes: Int?
    var orderedReading = false
    var contextualSteps = false
    var figures: [Figure] { sections.flatMap(\.figures) }
    var imageCaptions: [URL: String] = [:]
    // Preserve the four-asset ceiling for ordinary editions. A fifth private
    // raster is valid only for five independently bound, required steps.
    static func fiveRequiredSteps(_ sections: [Section]) -> Bool {
        let steps = sections.filter { $0.role == "step" }
        return steps.count == 5 && steps.allSatisfy {
            $0.figures.count == 1 && $0.figures.first?.required == true
        }
    }
    var verifiedScene = false
    var hasFiveRequiredSteps: Bool { Self.fiveRequiredSteps(sections) }

    var resourceImages: [URL] = []
    var durationLabel: String? {
        guard let seconds = mediaSeconds, seconds > 0 else { return nil }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    var isReading: Bool { item.reference.kind != .localActivity && item.reference.template != "U7" }
    // Keep playback, clipboard and estimates in the reader's order, even
    // when the user has collapsed a chapter. Do not de-duplicate spoken prose.
    var readingProse: String {
        let pieces = sections.flatMap { [$0.title, $0.body].compactMap { $0 } }
        return pieces.filter { !$0.isEmpty && $0 != item.title }
            .joined(separator: "\n\n")
            .replacingOccurrences(of: #"\[([^\]]+)\]\(https?://[^\s)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)https?://[^\s<>，。！？、）]+"#, with: "", options: .regularExpression)
    }
    var bodyText: String {
        if orderedReading {
            return ([item.title] + sections.flatMap { [$0.title, $0.body].compactMap { $0 } }).joined(separator: "\n\n")
        }
        var seen = Set<String>()
        return ([item.title, item.summary].compactMap { $0 } + sections.flatMap { [$0.title, $0.body].compactMap { $0 } })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: "\n\n")
    }
    // Preserve the exact server script in the in-memory article only. Never put
    // scripts into ForYouItem or the persisted history.
    var readAloudText: String?
    var podcastScript: String?

    private func usableScript(_ raw: String?) -> String? {
        guard let raw, (1...24_000).contains(raw.unicodeScalars.count),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return raw
    }

    func narration(mode: AlphaAPI.NarrationMode, fallbackLocale: String)
        -> (text: String, locale: String, edition: AlphaAPI.NarrationEdition?)? {
        let ref = item.reference
        if ref.kind == .dailyPost && (readAloudText != nil || podcastScript != nil || mode == .podcast) {
            guard sourceAvailable, let edition = ref.edition,
                  let locale = item.contentLanguage,
                  let text = usableScript(mode == .podcast ? podcastScript : readAloudText),
                  (1...96).contains(ref.itemID.utf8.count), (1...96).contains(edition.version.utf8.count)
            else { return nil }
            return (text, locale, AlphaAPI.NarrationEdition(postID: ref.itemID, version: edition.version, mode: mode))
        }
        // The owner/version endpoint only knows daily posts. Non-daily guides
        // and older articles retain the text-only request.
        guard mode == .article, let text = narrationText else { return nil }
        return (text, item.contentLanguage ?? fallbackLocale, nil)
    }

    var narrationText: String? {
        guard isReading, sourceAvailable else { return nil }
        if readAloudText != nil || podcastScript != nil {
            return usableScript(readAloudText)
        }
        guard item.summary?.isEmpty == false || !sections.isEmpty else { return nil }
        let text = orderedReading ? item.title.replacingOccurrences(of: #"(?i)https?://[^\s<>，。！？、）]+"#, with: "", options: .regularExpression) + "\n\n" + readingProse : bodyText
#if NURI_PUBLIC
        return text.utf16.count <= 24_000 ? text : String(text.prefix(12_000))
#else
        return text
#endif
    }
}

private enum ForYouRefresh: Sendable {
    case activitiesDisabled
    case cards(ForYouKind, [ForYouItem], retryAfter: Int?)
    case feedback([PushFeedbackRecord])
    case history([ForYouItem], incomplete: Bool = false, conversations: [String] = [])
    case failed
    case unauthorized
}

private struct ForYouService: Sendable {
    let token: String
    let language: ForYouLanguage
    let aiAllowed: Bool

#if !NURI_PUBLIC
    // Recheck read access and the pinned script before replaying downloaded audio.
    // A resume must not request a new translation or trigger another synthesis.
    func validatePlayback(_ ref: ForYouReference, edition: AlphaAPI.NarrationEdition,
                          locale: String, digest: SHA256.Digest) async throws {
        guard aiAllowed, ref.kind == .dailyPost, ref.itemID == edition.postID, ref.edition?.version == edition.version,
              ForYouReference.validID(ref.itemID) else { throw AlphaAPIError.invalidRequest }
        let route = query(ref.kind.endpoint + "/" + ref.itemID, [("locale", locale)])
        let result: ForYouEnvelope = try await AlphaAPI().get(route, token: token)
        guard result.state == "ready", let card = result.card, card.id == ref.itemID, card.edition == ref.edition,
              card.locale == locale, let script = (edition.mode == .podcast ? card.podcast_script : card.read_aloud_text),
              SHA256.hash(data: Data(script.utf8)) == digest else {
            throw AlphaAPIError.http(status: 409, code: nil)
        }
    }

    // Only unversioned prose may be split locally. The server checks the
    // entire script, edition and mode on every part of a published recording.
    func narrationFile(_ text: String, locale: String, grant: AlphaVoiceGrant,
                       edition: AlphaAPI.NarrationEdition?,
                       cached: AlphaNarrationPart?,
                       preview: @escaping @MainActor @Sendable (AlphaNarrationPart) -> Void) async throws -> URL {
        guard aiAllowed else { throw AlphaAPIError.invalidRequest }
        try await grant.validate(token: token)
        let chunks = edition == nil
            ? AlphaSegmentPlayer.chunks(text).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            : [text]
        guard !chunks.isEmpty else { throw AlphaAPIError.invalidRequest }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("alpha0-narration-\(UUID().uuidString).wav")
        do {
            // Each part has its own network deadline. A single whole-book
            // timer would abort long, otherwise healthy streams mid-sentence.
            try await writeNarration(to: file, chunks: chunks, locale: locale, grant: grant,
                                     edition: edition, cached: cached, preview: preview)
            try Task.checkCancellation()
            try await grant.validate(token: token)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private func writeNarration(to file: URL, chunks: [String], locale: String,
                                grant: AlphaVoiceGrant, edition: AlphaAPI.NarrationEdition?,
                                cached: AlphaNarrationPart?,
                                preview: @escaping @MainActor @Sendable (AlphaNarrationPart) -> Void) async throws {
        let api = AlphaAPI()
        let writer = try AVAudioFile(forWriting: file, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1, AVSampleRateKey: 24_000,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatInt16, interleaved: true)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 32_768) else {
            throw AlphaAPIError.invalidResponse
        }
        func append(_ part: AlphaNarrationPart, count: Int) throws {
            guard part.count == count else { throw AlphaAPIError.invalidResponse }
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
        for (index, text) in chunks.enumerated() {
            try Task.checkCancellation()
            let first: AlphaNarrationPart
            if chunks.count == 1, let cached { first = cached }
            else {
                first = try await api.downloadNarrationPart(text: text, locale: locale, voice: grant.voice, part: 0,
                                                            token: token, edition: edition, grant: grant)
            }
            try append(first, count: first.count)
            try Task.checkCancellation()
            try await grant.validate(token: token)
            if index == 0 && first.count > 1 { await preview(first) }
            // Preserve strict part order, including when a request is interrupted.
            for part in 1..<first.count {
                try Task.checkCancellation()
                let next = try await api.downloadNarrationPart(text: text, locale: locale, voice: grant.voice, part: part,
                                                              token: token, edition: edition, grant: grant,
                                                              waitForCapacity: true)
                try append(next, count: first.count)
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

    // The initial daily GET can claim a generation job that outlives the
    // request deadline. Recheck the same account/day once, then only follow
    // explicit pending responses. Never retry a write, denial or invalid media.
    func dailyEnvelope(_ kind: ForYouKind, path: String) async throws -> ForYouEnvelope {
        do {
            return try await AlphaAPI().get(path, token: token)
        } catch AlphaAPIError.timeout where kind == .dailyPost {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            try Task.checkCancellation()
            return try await AlphaAPI().get(path, token: token)
        }
    }

    func fetch(_ kind: ForYouKind) async -> ForYouRefresh {
        do {
            switch kind {
            case .dailyPost, .dailyVideo:
                let path = query(kind.endpoint, [("tz", TimeZone.current.identifier), ("locale", language.code)])
                let response = try await dailyEnvelope(kind, path: path)
                var card: ForYouItem?
                let day = AlphaHomeDays().today
                if response.state == "ready", let wire = response.card,
                   (wire.day ?? response.day) == day, response.day == nil || response.day == day {
                    card = try await validateMedia(article(wire, kind: kind))?.item
                }
                card?.recommendedAt = Self.stamp(response.generated_at)
                if card?.published == nil, card?.publicationDay == nil, let day = response.day, Self.dateOnly(day) {
                    card?.publicationDay = day
                }
                return .cards(kind, card.map { [$0] } ?? [],
                              retryAfter: response.state == "pending" ? response.pollDelay : nil)
            case .personalized:
                let path = query(kind.endpoint, [("presentation", "category_cards"),
                                                 ("tz", TimeZone.current.identifier)])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                // The personalized endpoint timestamps the envelope. Its individual
                // detail responses may carry neither this timestamp nor a publication.
                let generated = Self.stamp(response.generated_at)
                var cards: [ForYouItem] = []
                for card in response.items ?? [] {
                    try Task.checkCancellation()
                    var ref = reference(card, kind: kind, id: card.id ?? "")
                    if ref.feedRequestID == nil { ref.feedRequestID = ForYouReference.optionalID(response.feed_request_id) }
                    guard card.source_status == nil || card.source_status == "available",
                          let draft = article(card, kind: kind, context: ref) else { continue }
                    var item: ForYouItem
                    do {
                        guard let checked = try await validateMedia(draft) else { continue }
                        item = checked.item
                    } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
                    catch is CancellationError { throw CancellationError() }
                    catch { continue } // A broken required image affects only its own edition.
                    item.recommendedAt = generated
                    // A prepared "featured" pair can be selected automatically.
                    // A human selection needs explicit provenance from the server.
                    if card.is_editor_pick == true {
                        item.topicSelected = true
                        item.topicTitle = clean(card.topic_title, limit: 160) ?? clean(card.topic_label, limit: 160)
                        item.topicQuestion = clean(card.question, limit: 360)
                    }
                    cards.append(item)
                }
                return .cards(kind, cards,
                              retryAfter: response.publication_state == "preparing" ? response.pollDelay : nil)
#if NURI_PUBLIC
            case .localActivity: return .cards(kind, [], retryAfter: nil)
#else
            case .localActivity:
                let path = query(kind.endpoint, [("locale", language.code)])
                let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                guard response.state == "ready" || response.state == "empty" else { return .activitiesDisabled }
                let cards = response.state == "ready" ? response.items?.compactMap { article($0, kind: kind)?.item } ?? [] : []
                return .cards(kind, cards, retryAfter: nil)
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
        return history.freshPicks(found.filter { $0.canListen }, at: .now)
    }

    func delivered(excluding known: Set<String>? = nil,
                   progress: (@MainActor @Sendable ([ForYouItem]) -> Void)? = nil) async -> ForYouRefresh {
        do {
            // This endpoint has a single capped window and no offset or cursor.
            let response: ForYouDeliveryList = try await AlphaAPI().get("/notifications?limit=100", token: token)
            let calendar = Calendar.current
            let now = Date()
            let cutoff = calendar.date(byAdding: .day, value: -14, to: calendar.startOfDay(for: now)) ?? .distantPast
            var seen = known ?? []
            var incomplete = response.malformed
            var conversations: [String] = []
            let deliveries = response.items.prefix(100).filter { row in
                guard ForYouKind(rawValue: row.kind ?? "") != nil || row.kind == "follow_up" || row.kind == "care" else { return false }
                guard ForYouReference.validID(row.id), let sent = Self.stamp(row.sent_at) else {
                    incomplete = true
                    return false
                }
                return sent >= cutoff && sent <= now && seen.insert(row.id).inserted
            }
            var items: [ForYouItem] = []
            for offset in stride(from: 0, to: deliveries.count, by: 6) {
                guard !Task.isCancelled else { break }
                let batch = Array(deliveries.dropFirst(offset).prefix(6))
                let start = items.count
                // Preserve successful rows even when a sibling request times out.
                try await withThrowingTaskGroup(of: DeliveryResult.self) { group in
                    for delivery in batch {
                        group.addTask { try await deliveredItem(delivery) }
                    }
                    while let result = await group.nextResult() {
                        switch result {
                        case .success(.article(let item)): items.append(item)
                        case .success(.conversation(let id)): conversations.append(id)
                        case .success(.skip): break
                        case .failure(AlphaAPIError.unauthorized):
                            throw AlphaAPIError.unauthorized
                        case .failure:
                            incomplete = true
                        }
                    }
                }
                if let progress, items.count > start, !Task.isCancelled {
                    await progress(Array(items[start...]))
                }
            }
            return .history(progress == nil ? items : [], incomplete: incomplete, conversations: conversations)
        } catch AlphaAPIError.unauthorized {
            return .unauthorized
        } catch {
            return progress == nil ? .failed : .history([], incomplete: true)
        }
    }

    fileprivate enum DeliveryResult: Sendable {
        case article(ForYouItem)
        case conversation(String)
        case skip
    }

    fileprivate func deliveredItem(_ delivery: ForYouDelivery) async throws -> DeliveryResult {
        do {
            let detail: ForYouDelivery = try await AlphaAPI().get("/notifications/\(delivery.id)", token: token)
            guard detail.id == delivery.id, let target = detail.target else { return .skip }
            if delivery.kind == "care", target.id == nil, target.kind == "care" || target.kind == "follow_up" {
                return .conversation(delivery.id)
            }
            guard target.kind == delivery.kind || delivery.kind == "follow_up" ||
                  (delivery.kind == "care" && target.kind == ForYouKind.dailyPost.rawValue),
                  let kind = target.kind.flatMap(ForYouKind.init(rawValue:)),
                  let id = ForYouReference.optionalID(target.id), let sent = Self.stamp(delivery.sent_at),
                  let title = clean(target.title, limit: 360) ?? clean(delivery.title, limit: 360)
            else { return .skip }
#if NURI_PUBLIC
            guard kind != .localActivity else { return .skip }
#endif
            guard target.validEdition else { return .skip }
            let ref = reference(target, kind: kind, id: id)
            let summary = clean(target.summary, limit: 1100)
            let key = ForYouItem.fingerprint(reference: ref, sourceURL: safeURL(target.source_url), summary: summary, body: "")
            return .article(ForYouItem(reference: ref, title: title, summary: summary,
                             image: target.source_status == nil || target.source_status == "available"
                                ? safeURL(target.image_url) ?? safeURL(target.thumbnail_url) : nil,
                             source: clean(target.source_label), seenAt: sent, deliveryID: delivery.id, contentFingerprint: key,
                             previewPage: kind == .localActivity && target.event_source_verified == true &&
                                (target.source_status == nil || target.source_status == "available")
                                ? officialEventURL(target.source_url) : nil))
        } catch AlphaAPIError.http(404, _), AlphaAPIError.http(410, _) {
            // Deleted notifications should not keep the retry banner visible.
            return .skip
        }
    }

    private func publicArticle(_ topic: PushEditorialTopic, reference: ForYouReference) async throws -> ForYouArticle? {
        let path = query("/feed/\(topic.id)/detail", [("preferred_locale", language.code)])
        let card: ForYouWireCard
        do {
            // Anonymous reads omit the edition. Only an already saved, pinned
            // reference requires the signed-in rendition to verify its version.
            card = try await AlphaAPI().get(path, token: reference.edition == nil ? nil : token)
        } catch let error as AlphaAPIError where error.isTransient {
            try Task.checkCancellation()
            return reference.edition == nil ? topic.edition(language) : nil
        } catch AlphaAPIError.unauthorized {
            // An anonymous response cannot invalidate the signed-in session.
            if reference.edition != nil { throw AlphaAPIError.unauthorized }
            throw AlphaAPIError.invalidResponse
        }
        try Task.checkCancellation()
        guard card.id == topic.id, card.recommendation_id == nil,
              card.is_dynamic_research_card != true, card.related_session_id == nil,
              card.source_status == nil || card.source_status == "available",
              card.status != "permission_denied", card.retracted != true,
              let live = article(card, kind: .personalized, context: reference) else { return nil }
        return live
    }

    // Revalidate the exact video just before leaving the reader. Never ask
    // today's feed for a replacement and never regenerate a guide on a tap.
    func confirmOriginal(_ current: ForYouArticle) async throws -> Bool {
        let ref = current.item.reference
        guard ref.kind == .dailyVideo, ForYouReference.validID(ref.itemID),
              let original = current.originalURL else { return false }
        do {
            let path = query(ref.kind.endpoint + "/" + ref.itemID, [("locale", language.code)])
            let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
            guard response.state == "ready", let wire = response.card,
                  let live = article(wire, kind: .dailyVideo, context: ref) else { return false }
            return live.originalURL == original && live.item.reference.sameEdition(as: ref)
        } catch AlphaAPIError.http(let status, _) where [404, 409, 410].contains(status) { return false }
    }

    // Read-only recovery for reinstalls and devices that never received an alert.
    // Authenticate against the selected API. No history writes, event opens,
    // article generation or synthetic timestamps on this path.
    func recentReadable(_ filter: PushFilter, days: AlphaHomeDays) async throws -> [ForYouItem] {
        let path = query("/feed/recent-readable", [("category", filter.category),
                                                  ("tz", days.zone.identifier), ("locale", language.code)])
        let response: PreviousEnvelope = try await AlphaAPI().get(path, token: token)
        guard response.category == filter.category, response.day == days.today else { return [] }
        var cards: [ForYouItem] = []
        // Validate the complete response. The carousel handles placement
        // without discarding an article after an events-first history batch.
        for entry in response.items {
            try Task.checkCancellation()
            guard let row = entry.value, row.is_history, row.day < days.today,
                  Self.dateOnly(row.day), let kind = ForYouKind(rawValue: row.kind),
                  aiAllowed || kind == .localActivity, row.card.id == row.id,
                  row.card.day == nil || row.card.day == row.day,
                  let version = row.content_version, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  row.card.content_version == version,
                  let draft = article(row.card, kind: kind),
                  draft.sourceAvailable, draft.item.reference.template != "U7",
                  !draft.item.hasEnded(), filter.includes(draft.item),
                  draft.item.contentLanguage == nil || draft.item.contentLanguage == language.code
            else { continue }
            if filter == .podcasts && kind == .dailyPost {
                guard row.playback_mode == "podcast", draft.item.hasPodcast == true else { continue }
            }
            if kind == .localActivity && draft.item.activityEnd == nil { continue }
            do {
                guard var item = try await validateMedia(draft)?.item else { continue }
                item.publicationDay = row.day
                cards.append(item)
            } catch AlphaAPIError.unauthorized { throw AlphaAPIError.unauthorized }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        if cards.isEmpty && response.state == "partial" {
            // An upstream timeout is not a withdrawal. Check known IDs through
            // their authenticated read-only detail routes before going offline.
            throw AlphaAPIError.invalidResponse
        }
        return cards.sorted { ($0.publicationDay ?? "") > ($1.publicationDay ?? "") }
    }

    // Public guides have no recommendation ID or owner. They open only their
    // vetted source, never a made-up detail, feedback or playback request.
    func discoverGuides(_ lane: PushFilter) async throws -> P01PublicPage {
        let path = query("/feed/hot-topics", [("locale", language.code), ("category", lane.category), ("limit", "20")])
        let feed: ForYouPublicGuide.Feed = try await AlphaAPI().get(path)
        let current = feed.contract == "p01-v1"
        guard feed.state == "ready", feed.ranking_basis == "editorial_reviewed_at_desc",
              !feed.popularity_available, current || feed.contract == nil,
              feed.locale == language.code || (!current && feed.locale == nil),
              feed.category == lane.category || (!current && feed.category == nil) else { return P01PublicPage() }

        let now = Date()
        let categories = ["U1":"articles", "U2":"articles", "U3":"podcasts", "U4":"videos", "U6":"activities"]
        func publicURL(_ value: String, videoID: String? = nil) -> URL? {
            guard value.utf8.count <= 2048, let url = dailyPostURL(value),
                  let host = url.host?.lowercased(), host != AlphaAPI.baseURL.host?.lowercased(),
                  let last = host.split(separator: ".").last,
                  last.contains(where: { $0.isLetter }), !host.hasSuffix("."),
                  url.fragment == nil, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
            else { return nil }
            let path = parts.path.lowercased()
            guard !path.contains("/api/"), !path.hasSuffix("/api"), !path.contains("%"),
                  !path.contains("\\"), !path.contains("/../"), !path.contains("/./") else { return nil }
            if let id = videoID {
                guard id.range(of: "^[a-zA-Z0-9_-]{11}$", options: .regularExpression) != nil,
                      value == "https://www.youtube.com/watch?v=" + id else { return nil }
            } else if parts.query != nil { return nil }
            return url
        }

        func parse(_ row: ForYouPublicGuide.Row, upper: Bool) -> ForYouPublicGuide? {
            guard row.available, row.reading_kind == "resource_guide",
                  let reviewed = Self.stamp(row.reviewed_at), reviewed <= now,
                  let rawURL = row.source_url, let url = publicURL(rawURL, videoID: row.video_id),
                  let title = clean(row.title, limit: 360) else { return nil }
            let subtitle = clean(row.summary, limit: 380) ?? clean(row.publisher, limit: 120) ?? url.host
            // A legacy library topic has no edition or art. It is never a
            // fallback interpretation of a partially decoded released card.
            if !upper && row.id == nil && row.push_template == nil && row.content_version == nil {
                guard lane == .all || lane == .articles,
                      row.locale == nil || row.locale == language.code,
                      !["podcasts", "activities", "videos"].contains(row.category ?? ""),
                      row.video_id == nil, row.starts_at == nil, row.ends_at == nil,
                      row.cover == nil, row.thumbnail == nil, row.image_url == nil,
                      row.thumbnail_url == nil, row.visual_required != true else { return nil }
                let expiry = row.valid_until == nil ? Date.distantFuture : Self.stamp(row.valid_until)
                guard let expiry, expiry > now else { return nil }
                return ForYouPublicGuide(url: url, title: title, subtitle: subtitle,
                                         cover: nil, thumbnail: nil, version: nil, validUntil: expiry, isActivity: false)
            }

            guard current, row.locale == language.code, let template = row.push_template,
                  let category = categories[template], row.category == category,
                  lane == .all || lane.category == category,
                  (template == "U4") == (row.video_id != nil),
                  let id = row.id, id.range(of: "^pub_[0-9a-f]{32}$", options: .regularExpression) != nil,
                  let version = row.content_version, version.range(of: "^ver_[0-9a-f]{32}$", options: .regularExpression) != nil,
                  clean(row.publisher) != nil, clean(row.summary) != nil,
                  var expiry = Self.stamp(row.valid_until), expiry > now else { return nil }
            if template == "U6" {
                guard let start = Self.stamp(row.starts_at), let end = Self.stamp(row.ends_at),
                      now < start, start < end, row.online != false, row.registration_open != false else { return nil }
                expiry = min(expiry, end)
            } else if row.starts_at != nil || row.ends_at != nil { return nil }

            let placement = upper ? "cover" : "topic"
            func image(_ asset: ForYouPublicGuide.Asset, slot: String, alias: String?) -> P01PublicImage? {
                guard asset.permitted, asset.slot == slot, asset.source_url == rawURL,
                      asset.content_version == nil || asset.content_version == version,
                      asset.role == nil || asset.role == asset.source_slot,
                      alias == nil || alias == asset.url,
                      asset.asset_id.range(of: "^pub_[0-9a-f]{32}$", options: .regularExpression) != nil,
                      let destination = publicURL(asset.url), destination != url,
                      let date = Self.stamp(asset.expires_at), date > now,
                      let alt = clean(asset.alt, limit: 500), let credit = clean(asset.credit, limit: 300)
                else { return nil }
                if slot == "cover" {
                    guard asset.source_slot == placement else { return nil }
                } else if asset.source_slot != "thumbnail" {
                    guard asset.source_slot == placement, let original = row.cover,
                          original.url == asset.url, original.asset_id == asset.asset_id,
                          original.origin == asset.origin, original.license == asset.license,
                          original.expires_at == asset.expires_at else { return nil }
                }
                // Match public_selection.py: four ASCII fields, compact JSON
                // array, first 16 SHA-256 bytes as lowercase hex.
                guard let bytes = try? JSONEncoder().encode([id, version, slot, asset.asset_id]) else { return nil }
                let key = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
                guard key == asset.cache_key else { return nil }
                return P01PublicImage(url: destination, generated: asset.generated, alt: alt, credit: credit,
                                      expiresAt: min(date, expiry), cacheKey: key)
            }

            // Only the nested grants authorize display. Never fall back to
            // an alias when an asset is malformed, expired or explicitly denied.
            let cover = row.cover.flatMap { image($0, slot: "cover", alias: row.image_url) }
            let thumbnail = row.thumbnail.flatMap { image($0, slot: "thumbnail", alias: row.thumbnail_url) }
            guard (row.cover == nil && row.image_url == nil && row.visual_required != true) || cover != nil,
                  (row.thumbnail == nil && row.thumbnail_url == nil) || thumbnail != nil else { return nil }
            return ForYouPublicGuide(url: url, title: title, subtitle: subtitle,
                                     cover: cover, thumbnail: thumbnail, version: version, validUntil: expiry, isActivity: template == "U6")
        }

        var seen = Set<String>(), images = Set<URL>()
        func collect(_ entries: [ForYouPublicGuide.Entry]?, upper: Bool) -> [ForYouPublicGuide] {
            var result = [ForYouPublicGuide]()
            for entry in entries ?? [] {
                guard let row = entry.row, let guide = parse(row, upper: upper) else { continue }
                let key = ForYouItem.sourceKey(guide.url)
                let art = Set([guide.cover?.url, guide.thumbnail?.url].compactMap { $0 })
                guard images.isDisjoint(with: art), seen.insert(key).inserted else { continue }
                images.formUnion(art)
                result.append(guide)
            }
            return result
        }
        let cards = collect(feed.cards, upper: true)
        let topics = collect(feed.items, upper: false)
        return P01PublicPage(cards: cards, items: topics)
    }

    // Only detail paths with no delivery, translation or generation side effects.
    // Check the exact edition including required illustrations before showing it.
    func previousPreview(_ original: ForYouItem) async throws -> ForYouItem? {
        let ref = original.reference
        guard !aiAllowed, ref.kind == .dailyPost || ref.kind == .dailyVideo,
              ForYouReference.validID(ref.itemID) else { return nil }
        // Passing a target language to the old video API can create translations.
        let base = ref.kind.endpoint + "/" + ref.itemID
        let path = ref.kind == .dailyVideo ? base : query(base, [("locale", language.code)])
        let reply: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
        guard reply.state == "ready", let wire = reply.card, wire.id == ref.itemID,
              let article = try await validateMedia(self.article(wire, kind: ref.kind, context: ref)), article.sourceAvailable,
              !article.item.hasEnded(), article.item.contentLanguage == nil || article.item.contentLanguage == language.code
        else { return nil }
        var result = article.item
        if result.published == nil && result.publicationDay == nil { result.publicationDay = reply.day ?? original.publicationDay }
        result.recommendedAt = original.recommendedAt ?? result.recommendedAt
        return result
    }

    func detail(_ reference: ForYouReference) async throws -> ForYouArticle? {
        try await validateMedia(resolveArticleDetail(reference))
    }

    func validateMedia(_ result: ForYouArticle?) async throws -> ForYouArticle? {
        guard var article = result, article.orderedReading else { return result }
        let required = article.figures.filter(\.required)
        let privateImages = required.filter { $0.privateRow != nil }
        if !privateImages.isEmpty {
            // A chapter-only edition has no lead image. Fetch and validate its
            // illustrations without promoting the first chapter to a cover.
            guard privateImages.count <= (article.verifiedScene ? 6 : (article.hasFiveRequiredSteps ? 5 : 4)),
                  article.verifiedScene || privateImages.contains(where: \.designatedCover) || privateImages.allSatisfy(\.chapter) ||
                  article.contextualSteps else {
                throw AlphaAPIError.invalidResponse
            }
            let images = try await withThrowingTaskGroup(of: (String, Data).self) { group in
                var verified = [String: Data]()
                for (index, figure) in privateImages.enumerated() {
                    if index >= 2, let (id, bytes) = try await group.next() { verified[id] = bytes }
                    group.addTask {
                        guard let row = figure.privateRow else { throw AlphaAPIError.invalidResponse }
                        let bytes = try await AlphaAPI().readerAsset(row: row, asset: figure.id, url: figure.url, token: token)
                        let key = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
                        guard "ill_" + key == figure.id,
                              let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                              CGImageSourceGetCount(src) == 1,
                              let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                              let width = properties[kCGImagePropertyPixelWidth] as? Int,
                              let height = properties[kCGImagePropertyPixelHeight] as? Int,
                              (1...4096).contains(width), (1...4096).contains(height),
                              CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
                        else { throw AlphaAPIError.invalidResponse }
                        return (figure.id, bytes)
                    }
                }
                for try await (id, bytes) in group { verified[id] = bytes }
                return verified
            }
            try Task.checkCancellation()
            for i in article.sections.indices {
                for j in article.sections[i].figures.indices {
                    let figure = article.sections[i].figures[j]
                    guard figure.privateRow != nil else { continue }
                    guard let bytes = images[figure.id] else { throw AlphaAPIError.invalidResponse }
                    article.sections[i].figures[j].sessionImage = bytes
                    if figure.designatedCover { article.item.sessionCover = bytes }
                }
            }
        }
        guard !required.isEmpty else { return article }
        try Task.checkCancellation()
        // One image per exact URL, edition and decoder purpose. A shared sprite can
        // contain multiple mandatory steps: validate every crop, not just one.
        let groups = Dictionary(grouping: required.filter { $0.privateRow == nil }) {
            RequiredRaster(url: $0.url, sprite: $0.crop != nil, edition: $0.edition)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var active = 0
            for (key, figures) in groups {
                if active == 2 {
                    _ = try await group.next()
                    active -= 1
                }
                try Task.checkCancellation()
                group.addTask {
                    try await Self.verifyRaster(key, figures: figures)
                }
                active += 1
            }
            while try await group.next() != nil {}
        }
        try Task.checkCancellation()
        return article
    }

    private struct RequiredRaster: Hashable, Sendable {
        let url: URL
        let sprite: Bool
        let edition: PushEdition?
    }

    private static func verifyRaster(_ key: RequiredRaster, figures: [ForYouArticle.Figure]) async throws {
        try Task.checkCancellation()
        // Match ReadingFigureView exactly. An OG image, icon, placeholder or
        // alternate source is never evidence for an instructional picture.
        guard let figure = figures.first else { throw AlphaAPIError.invalidResponse }
        let bitmap = await PushMediaLoader.shared.image(
            primary: key.url, page: nil, purpose: key.sprite ? .sprite : .cover,
            edition: figure.edition, retryRequired: true
        )
        try Task.checkCancellation()
        guard let bitmap, let cg = bitmap.cgImage, cg.width > 0, cg.height > 0,
              bitmap.scale.isFinite, bitmap.scale > 0 else { throw AlphaAPIError.invalidResponse }
        guard key.sprite else { return }
        let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        let scaling = CGAffineTransform(scaleX: bitmap.scale, y: bitmap.scale)
        for figure in figures {
            try Task.checkCancellation()
            guard let rect = figure.crop, rect.width > 0, rect.height > 0,
                  rect.minX >= 0, rect.minY >= 0 else { throw AlphaAPIError.invalidResponse }
            let pixels = rect.applying(scaling)
            // Only tolerate subpixel downsampling rounding at the raster edge.
            guard bounds.insetBy(dx: -0.5, dy: -0.5).contains(pixels),
                  let crop = cg.cropping(to: pixels.intersection(bounds)),
                  crop.width > 0, crop.height > 0 else { throw AlphaAPIError.invalidResponse }
        }
    }

    private func resolveArticleDetail(_ reference: ForYouReference) async throws -> ForYouArticle? {
        if reference.publicTopic == true {
            guard let topic = reference.editorial else { return nil }
            return try await publicArticle(topic, reference: reference)
        }
        guard ForYouReference.validID(reference.itemID) else { return nil }
        let itemID = reference.itemID
        let card: ForYouWireCard?
        var generated: Date?
        var envelopeDay: String?
        switch reference.kind {
        case .dailyPost, .dailyVideo:
            var fields: [(String, String?)] = [("locale", language.code)]
            if reference.kind == .dailyPost && aiAllowed { fields.append(("translate", "1")) }
            let path = query(reference.kind.endpoint + "/" + itemID, fields)
            let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
            card = response.state == "ready" ? response.card : nil
            generated = Self.stamp(response.generated_at)
            envelopeDay = response.day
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
                ("prepared_content_set_id", ForYouReference.optionalID(reference.contentSetID))
            ])
            card = try await AlphaAPI().get(path, token: token)
        }
        guard let card, card.id == itemID else { return nil }
        var result = article(card, kind: reference.kind, context: reference)
        result?.item.recommendedAt = generated
        if result?.item.published == nil, result?.item.publicationDay == nil,
           let day = envelopeDay, Self.dateOnly(day) { result?.item.publicationDay = day }
        if reference.kind == .dailyVideo, aiAllowed, result != nil, clean(card.summary) == nil {
            struct VideoSummary: Decodable { let summary, content_id, content_version: String? }
            if let summary: VideoSummary = try? await AlphaAPI().get(query(
                reference.kind.endpoint + "/" + itemID + "/summary", [("locale", language.code)]
            ), token: token), let synopsis = clean(summary.summary) {
                // The old summary endpoint persists its result, changing the
                // video revision. Never splice unversioned prose into a pinned card.
                if let before = card.edition, summary.content_id == nil, summary.content_version == nil {
                    let path = query(reference.kind.endpoint + "/" + itemID, [("locale", language.code)])
                    let response: ForYouEnvelope = try await AlphaAPI().get(path, token: token)
                    guard response.state == "ready", let updated = response.card,
                          updated.id == itemID, updated.edition?.id == before.id,
                          updated.video_id == card.video_id, updated.source_url == card.source_url,
                          updated.locale == card.locale, clean(updated.summary) == synopsis,
                          var refreshed = article(updated, kind: .dailyVideo) else { return nil }
                    refreshed.item.recommendedAt = Self.stamp(response.generated_at) ?? generated
                    if refreshed.item.publicationDay == nil { refreshed.item.publicationDay = result?.item.publicationDay }
                    return refreshed
                }
                if summary.content_id != nil || summary.content_version != nil {
                    guard let version = PushEdition(summary.content_id, summary.content_version),
                          version == card.edition else { return result }
                }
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

    fileprivate func query(_ path: String, _ fields: [(String, String?)]) -> String {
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
            feedRequestID: ForYouReference.optionalID(card.feed_request_id), edition: card.edition)
    }

    // Only collapse aliases of the same document. Keep IDs in query
    // parameters, including the IDs used by video and social-media sites.
    private func readingKey(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.host = parts.host?.lowercased()
        parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        if let query = parts.percentEncodedQuery {
            let retained = query.split(separator: "&").filter { pair in
                let name = pair.prefix(while: { $0 != "=" }).lowercased()
                return !name.hasPrefix("utm_") && !["fbclid", "gclid", "msclkid"].contains(name)
            }
            parts.percentEncodedQuery = retained.isEmpty ? nil : retained.joined(separator: "&")
        }
        return parts.string ?? url.absoluteString
    }

    private func readingTarget(_ url: URL, anchor: String) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if anchor.hasPrefix("#") {
            parts.fragment = String(anchor.dropFirst())
        } else if let value = anchor.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            parts.percentEncodedFragment = ":~:text=" + value
        }
        return dailyPostURL(parts.string)
    }

    // A scene belongs to a particular passage and edition, not just a topic.
    // Recompute the server's slot key from the binding rather than trusting the URL.
    private func matchesScene(_ asset: ForYouWireCard.Asset, id: String, edition: PushEdition?,
                              block: ForYouWireCard.Block, role: String, text: String) -> Bool {
        guard let edition, let key = block.key, let type = asset.role,
              asset.belongs(to: edition, block: key),
              asset.block_id == key, asset.asset_id == id, asset.display_allowed == true,
              (block.visualRequired ?? block.visual_required) == true,
              let values = try? JSONSerialization.data(withJSONObject: [edition.id, edition.version, key, type, id],
                                                       options: [.withoutEscapingSlashes]),
              SHA256.hash(data: values).prefix(16).map({ String(format: "%02x", $0) }).joined() == asset.cache_key,
              let caption = asset.caption else { return false }
        switch role {
        case "intro": guard type == "cover" || type == "intro_illustration" else { return false }
        case "step": guard type == "step_illustration" else { return false }
        case "section": guard type == "chapter_illustration" else { return false }
        default: return false
        }
        let first = text.range(of: #"(?<=[。！？])|(?<=[.!?])\s+"#, options: .regularExpression)?.lowerBound ?? text.endIndex
        let sentence = String(text[..<first]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (4...180).contains(sentence.count) else { return false }
        if asset.requires_auth == true { return caption == sentence }
        return asset.origin == "original" && asset.source_id != nil && caption.hasPrefix(sentence + " · ")
    }

    private func bindReading(_ card: ForYouWireCard, to result: inout ForYouArticle, daily: Bool) -> Bool {
        typealias Source = ForYouArticle.Source
        typealias Section = ForYouArticle.Section
        typealias Block = ForYouWireCard.Block
        let structured = card.structuredReading
        let scene = card.visual_policy == "scene-v1"
        if scene && (!structured || card.art_contract != "context-v2" || result.item.reference.kind != .dailyPost) { return false }
        let blocks = card.blocks ?? []
        let sources = card.source_index ?? card.sources ?? []
        let prior = Dictionary(result.links.map { (readingKey($0.url), $0) }, uniquingKeysWith: { a, _ in a })
        var index = [String: Source]()
        var versions = [String: String]()
        var ambiguous = Set<String>()
        for row in sources {
            guard let id = clean(row.sourceId ?? row.source_id) else { continue }
            guard index[id] == nil else { ambiguous.insert(id); continue }
            guard row.display_allowed != false, row.displayAllowed != false,
                  !["retracted", "withdrawn", "removed", "expired", "unavailable", "permission_denied", "pending"].contains(row.status ?? ""),
                  let url = dailyPostURL(row.canonicalUrl ?? row.canonical_url ?? row.url) else { continue }
            let old = prior[readingKey(url)]
            let preview = safeURL(row.thumbnail_url) ?? safeURL(row.image_url) ?? old?.thumbnail
            index[id] = Source(title: clean(row.title) ?? old?.title ?? clean(row.label), url: url,
                               publisher: clean(row.publisher) ?? old?.publisher, thumbnail: preview,
                               kind: row.kind, label: clean(row.label), author: clean(row.author))
            versions[id] = clean(row.sourceVersion ?? row.source_version)
        }
        for id in ambiguous { index[id] = nil }
        let citations = Dictionary(grouping: card.citations ?? [], by: { $0.key ?? "" })
        let assets = Dictionary(grouping: card.assets ?? [], by: { $0.key ?? "" })
        let identified = Dictionary(grouping: blocks, by: { $0.key ?? "" })

        // Modern blocks are the actual article. Legacy blocks are annotations
        // only: never replace a permission-filtered story with its index.
        var pieces = result.sections
        if structured {
            guard !blocks.isEmpty, !identified.keys.contains(""), identified.count == blocks.count else { return false }
            pieces = []
            var chapter: String?
            var chapters = Set<String>()
            var hasBody = false
            for (i, block) in blocks.enumerated() {
                guard let body = clean(block.text, limit: 24_000), let role = block.kind else { return false }
                var heading = clean(block.heading ?? block.title, limit: 360)
                var sectionID: String?
                switch role {
                case "intro" where i == 0: break
                case "step" where daily, "tip" where daily: hasBody = true
                case "caution" where daily && i == blocks.count - 1: break
                case "section" where !daily, "paragraph" where !daily:
                    sectionID = clean(block.sectionId ?? block.section_id) ?? block.key
                    guard let key = sectionID else { return false }
                    if chapter != key {
                        guard chapters.insert(key).inserted, heading != nil else { return false }
                        chapter = key
                    } else { heading = nil }
                    hasBody = true
                case "summary" where !daily && i == blocks.count - 1: break
                default: return false
                }
                pieces.append(Section(title: heading, body: body, blockID: block.key, sectionID: sectionID, role: role == "tip" ? "step" : (role == "paragraph" ? "section" : role)))
            }
            guard hasBody, daily || pieces.last?.role == "summary" else { return false }
            result.item.summary = clean(card.summary, limit: 1_500) ?? pieces.first(where: { $0.role == "intro" })?.body ?? pieces.last(where: { $0.role == "summary" })?.body
        } else {
            for i in pieces.indices where pieces[i].role == nil {
                pieces[i].role = daily ? "step" : (pieces[i].title == nil ? "paragraph" : "section")
            }
            if let summary = result.item.summary, !pieces.contains(where: { $0.body == summary }) {
                let extra = Section(title: nil, body: summary, role: daily ? "intro" : "summary")
                if daily { pieces.insert(extra, at: 0) } else { pieces.append(extra) }
            }
        }

        var whole: [Source] = []
        var used = Set<String>()
        var requiredImages = Set<String>()
        var boundAssets = Set<String>()
        for i in pieces.indices {
            let row = pieces[i]
            let matches: [Block]
            if let key = row.blockID {
                matches = identified[key] ?? []
            } else {
                matches = blocks.filter {
                    ($0.kind == row.role || ($0.kind == "guide" && !daily) ||
                        (daily && row.role == "step" && $0.kind == "takeaway")) &&
                        clean($0.text, limit: 24_000) == row.body
                }
            }
            guard matches.count == 1, let block = matches.first, clean(block.text, limit: 24_000) == row.body else {
                if structured { return false }
                continue
            }
            pieces[i].blockID = block.key
            if !structured && pieces[i].title == nil { pieces[i].title = clean(block.heading ?? block.title, limit: 360) }
            let direct = block.source_ids ?? block.sourceIds ?? []
            var linked = Set<String>()
            var sectionLinks = [Source]()
            var position = [String: Int]()
            func add(_ id: String, anchor: String? = nil, note: String? = nil) {
                guard let source = index[id] else { return }
                linked.insert(id)
                let key = readingKey(source.url)
                if used.insert(key).inserted { whole.append(source) }
                let slot = position[key] ?? sectionLinks.count
                if slot == sectionLinks.count {
                    position[key] = slot
                    sectionLinks.append(source)
                }
                if let anchor, sectionLinks[slot].target == nil {
                    sectionLinks[slot].target = readingTarget(source.url, anchor: anchor)
                }
                if let note, !sectionLinks[slot].notes.contains(note) { sectionLinks[slot].notes.append(note) }
            }
            for key in block.citationIds ?? block.citation_ids ?? [] {
                guard !key.isEmpty, let candidates = citations[key], candidates.count == 1, let c = candidates.first,
                      let id = c.sourceId ?? c.source_id, index[id] != nil,
                      (c.blockId ?? c.block_id ?? block.key) == block.key,
                      (c.reviewStatus ?? c.review_status ?? "approved") == "approved",
                      let version = versions[id], version == (c.sourceVersion ?? c.source_version),
                      let anchor = clean(c.anchor, limit: 800) else {
                    if structured { return false }
                    continue
                }
                add(id, anchor: c.scope == "source" ? nil : anchor, note: clean(c.note))
            }
            // Old Alpha source_ids describe a source-level link, not a
            // verified anchor. Do not promote them to editorial citations.
            if !structured { for id in direct { add(id) } }
            if structured && (sectionLinks.isEmpty || (!direct.isEmpty && Set(direct) != linked)) { return false }
            pieces[i].links = sectionLinks
            let required = block.visualRequired ?? block.visual_required ?? false
            if structured && card.subtype == "visual_steps" && row.role == "step" &&
                (card.assets?.count ?? 0) > 4 && card.assets?.contains(where: { $0.requires_auth == true }) == true &&
                !required { return false }
            var ids = Set<String>()
            for key in block.assetIds ?? block.asset_ids ?? [] {
                guard !key.isEmpty, ids.insert(key).inserted, let candidates = assets[key], candidates.count == 1,
                      let asset = candidates.first, asset.displayable,
                      asset.belongs(to: card.edition, block: block.key),
                      var figure = readingFigure(asset, id: key, role: row.role, linked: linked, structured: structured, card: card, ref: result.item.reference) else {
                    if required { return false }
                    continue
                }
                if scene && !matchesScene(asset, id: key, edition: card.edition, block: block, role: row.role ?? "", text: row.body) {
                    return false
                }
                if structured && !boundAssets.insert(key).inserted { return false }
                figure.required = required || figure.privateRow != nil || card.cover_asset_id == key
                figure.edition = card.edition
                figure.designatedCover = card.cover_asset_id == key
                if figure.required && !requiredImages.insert(figure.url.absoluteString + String(describing: figure.crop)).inserted { return false }
                pieces[i].figures.append(figure)
                pieces[i].images.append(figure.url)
                result.imageCaptions[figure.url] = figure.alt
            }
            if required && pieces[i].figures.isEmpty { return false }
        }
        if structured && card.subtype == "visual_steps" && !pieces.contains(where: { $0.role == "step" && !$0.figures.isEmpty }) {
            return false
        }
        if !structured {
            // For legacy cards the server publishes an article bibliography,
            // even when only a subset of paragraphs has explicit mappings.
            // Never attach this bibliography to an unbound paragraph.
            used.removeAll()
            let legacy = card.source_index == nil ? result.links : sources.compactMap { index[$0.source_id ?? ""] }
            whole = legacy.filter { used.insert(readingKey($0.url)).inserted }
        }
        if structured {
            if let cover = card.cover_asset_id, !boundAssets.contains(cover) { return false }
            if scene {
                guard let lead = pieces.first, lead.role == "intro", lead.figures.count == 1,
                      lead.figures.first?.designatedCover == true,
                      boundAssets.count == card.assets?.count else { return false }
                var seen = Set<String>()
                var slots = 0
                for part in pieces.dropFirst() {
                    let needsImage = daily ? part.role == "step"
                        : part.role == "section" && part.sectionID.map { seen.insert($0).inserted } == true
                    guard part.figures.count == (needsImage ? 1 : 0) else { return false }
                    if needsImage { slots += 1 }
                }
                guard (3...5).contains(slots), boundAssets.count == slots + 1 else { return false }
                result.verifiedScene = true
            }
            if daily && card.art_contract == "context-v2" {
                // A U1 may spend its full illustration budget on steps. A body
                // figure is never a cover in this contract. Legacy gates stay intact.
                let intros = pieces.filter { $0.role == "intro" }.flatMap(\.figures)
                guard intros.count <= 1, intros.first?.id == card.cover_asset_id,
                      intros.isEmpty || (pieces.first?.role == "intro" && pieces.first?.figures.first?.cover == true)
                else { return false }
                if card.push_template == "U1", card.subtype == "visual_steps" {
                    let steps = pieces.filter { $0.role == "step" }
                    guard !steps.isEmpty, steps.count <= (scene ? 5 : 4), steps.allSatisfy({
                        $0.figures.count == 1 && $0.figures[0].required && !$0.figures[0].cover
                    }) else { return false }
                    result.contextualSteps = true
                }
            }
            // Check declarations too. A malformed optional private asset must
            // not silently turn into an image-free article.
            let declared = card.assets ?? []
            let restricted = declared.filter { $0.requires_auth == true || $0.role == "intro_illustration" }
            if !restricted.isEmpty {
                let limit = scene ? 6 : (card.subtype == "visual_steps" && ForYouArticle.fiveRequiredSteps(pieces) ? 5 : 4)
                guard declared.count <= limit, restricted.allSatisfy({ asset in
                    asset.requires_auth == true && boundAssets.contains(asset.key ?? "")
                }) else { return false }
            }
            if !pieces.contains(where: { $0.role == "intro" }), let summary = clean(card.summary, limit: 1_500),
               !pieces.contains(where: { $0.body == summary }) {
                pieces.insert(.init(title: nil, body: summary, role: "intro"), at: 0)
            }
        }
        guard !result.sourceAvailable || !whole.isEmpty else { return false }
        result.links = whole
        result.sections = pieces
        result.orderedReading = true
        if structured {
            let cover = pieces.flatMap(\.figures).first { figure in
                card.cover_asset_id.map { figure.id == $0 } ?? figure.cover
            }
            if let cover, cover.crop == nil {
                result.item.coverExpiry = cover.expiresAt
                if cover.privateRow == nil {
                    if cover.expiresAt == nil { result.item.image = cover.url }
                    else { result.item.image = nil; result.item.licensedCover = cover.url }
                }
            }
        }
        return true
    }

    private func readingFigure(_ asset: ForYouWireCard.Asset, id: String, role: String?,
                               linked: Set<String>, structured: Bool, card: ForYouWireCard,
                               ref: ForYouReference) -> ForYouArticle.Figure? {
        if let until = asset.expires_at {
            guard let expiry = Self.stamp(until), expiry > Date() else { return nil }
        }
        guard asset.displayable, let alt = clean(asset.alt, limit: 360),
              let type = asset.role, let rawURL = asset.url else { return nil }
        let origin = clean(asset.origin, limit: 140)
        let generated = asset.generated == true || asset.ai_generated == true || asset.aiGenerated == true ||
            ["ai", "ai_generated", "ai_illustration"].contains(origin?.lowercased() ?? "")
        let label = language.copy("AI illustration", "AI 示意图", "AI 示意圖")
        let source = asset.sourceId ?? asset.source_id
        let cover = type == "cover" || type == "intro_illustration"
        let url: URL
        var ownerRow: String?
        var creditURL: URL?
        if asset.requires_auth == true {
            guard structured, ref.kind == .dailyPost, ref.edition != nil, asset.block_id != nil,
                  asset.generated == true, origin == "ai_generated", asset.display_allowed == true,
                  asset.license == "nuri_generated", source == nil, asset.crop == nil, asset.xywh == nil,
                  (type == "intro_illustration" && role == "intro" && card.cover_asset_id == id &&
                    card.blocks?.first?.key == asset.block_id) ||
                    (type == "step_illustration" && role == "step") ||
                    (type == "chapter_illustration" && role == "section"),
                  let canonical = AlphaAPI.readerAssetURL(row: ref.itemID, asset: id, supplied: rawURL)
            else { return nil }
            url = canonical
            ownerRow = ref.itemID
        } else {
            guard let external = safeURL(rawURL),
                  !(external.host == AlphaAPI.baseURL.host && external.path.hasPrefix("/api/feed/daily-post/")),
                  !id.hasPrefix("ill_") || !generated else { return nil }
            url = external
            // The published projection omits the per-asset review fields after
            // the owner has checked them. Explicit rejections still take priority.
            let license = clean(asset.license)?.lowercased().replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
            let denied = ["denied","unknown","pending","unverified","link_only","仅可贴链","僅可貼鏈",
                          "只可贴链","禁止展示","不可展示","no_display","fixture_only"]
            guard license.map({ !denied.contains($0) }) ?? true else { return nil }
            let reviewed = card.publishable == true && card.publication_status == "published" &&
                card.preview == false && ref.edition != nil && license != nil
            if reviewed { creditURL = dailyPostURL(asset.source_url) }
            guard (reviewed || ((asset.status ?? (structured ? "" : "available")) == "available" &&
                  (asset.reviewStatus ?? asset.review_status ?? (structured ? "" : "approved")) == "approved" &&
                  (asset.displayAllowed ?? asset.display_allowed ?? !structured))),
                  (source.map { linked.contains($0) || creditURL != nil } ?? (structured && type != "source_image"))
            else { return nil }
            switch type {
            case "cover": guard role == "intro" else { return nil }
            case "step", "step_image", "step_illustration", "instructional_step": guard role == "step" else { return nil }
            case "chapter_illustration": guard role == "section" else { return nil }
            case "illustration", "source_image", "diagram", "nuri_diagram": break
            default: return nil
            }
        }
        var crop: CGRect?
        if let r = asset.crop?.pixels ?? asset.xywh {
            guard asset.xywh == nil || r == asset.xywh, r.count == 4,
                  r.allSatisfy({ (0...65_536).contains($0) }), r[2] > 0, r[3] > 0 else { return nil }
            crop = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
        }
        let credit = generated ? label : clean(asset.source_title, limit: 140) ?? origin
        var caption = clean(asset.caption, limit: 360)
        if generated, let value = caption, ["AI illustration", "AI 示意图", "AI 示意圖"].contains(value) { caption = nil }
        let line = [caption, credit == caption ? nil : credit].compactMap { $0 }.joined(separator: " · ")
        var figure = ForYouArticle.Figure(id: id, url: url, alt: alt, caption: line.isEmpty ? nil : line, crop: crop, cover: cover)
        figure.expiresAt = Self.stamp(asset.expires_at)
        figure.privateRow = ownerRow
        figure.chapter = role == "section"
        figure.creditURL = creditURL
        return figure
    }

    fileprivate func article(_ card: ForYouWireCard, kind: ForYouKind, context: ForYouReference? = nil) -> ForYouArticle? {
        guard var result = decodeArticle(card, kind: kind, context: context) else { return nil }
        // Legacy APIs omit this field. Only an explicit status gates actions.
        if let status = card.source_status { result.sourceAvailable = status == "available" }
        if kind == .dailyPost || (kind == .personalized && (result.item.reference.template ?? "U2") == "U2") {
            guard bindReading(card, to: &result, daily: kind == .dailyPost && result.item.reference.template != "U2") else { return nil }
        }
        if !card.structuredReading, result.sourceAvailable, !result.links.isEmpty,
           card.assets?.isEmpty != false, result.figures.isEmpty {
            ReadingLibrary.illustrateKnownEdition(&result, language)
        }
        // Resource galleries use the verified event/recall's own photos only.
        // Never treat a registration page or an unrelated source as its album.
        if !result.isReading, result.sourceAvailable, let primary = card.primary_source_id,
           !primary.isEmpty, let source = result.links.first,
           let index = card.source_index, index.filter({ $0.source_id == primary }).count == 1,
           let record = index.first(where: { $0.source_id == primary }), safeURL(record.url) == source.url {
            var seen = Set<URL>()
            for asset in card.assets ?? [] where asset.source_id == primary {
                guard asset.displayable, asset.belongs(to: card.edition, block: nil),
                      let url = safeURL(asset.url), seen.insert(url).inserted else { continue }
                result.resourceImages.append(url)
                result.imageCaptions[url] = clean(asset.alt, limit: 360)
            }
            if result.item.image == nil { result.item.image = result.resourceImages.first }
        }
        // Use only the validated episode or video, never a secondary citation.
        if result.sourceAvailable, kind == .dailyVideo || result.item.reference.template == "U3" {
            let candidate: URL?
            if kind == .dailyVideo, let id = card.video_id {
                candidate = verifiedYouTube(card.source_url, id: id)
            } else if kind == .personalized, result.item.reference.template == "U3",
                      let m = card.original_media, m.kind == "podcast", m.source_verified == true, clean(m.title) != nil, clean(m.publisher) != nil {
                candidate = safeURL(m.url)
            } else { candidate = nil }
            if let url = candidate {
                if let primary = card.primary_source_id, !primary.isEmpty {
                    let matches = (card.source_index ?? []).filter { $0.source_id == primary }
                    if matches.count == 1, safeURL(matches.first?.url) == url,
                       card.original_media?.source_id.map({ $0 == primary }) ?? true {
                        result.originalURL = url
                    }
                } else if card.source_index == nil && card.original_media?.source_id == nil {
                    // Existing authenticated legacy feeds have no indexed source contract.
                    result.originalURL = url
                }
            }
        }
        // A verified media identifier and matching indexed source are required.
        // A syntactically valid external URL alone cannot establish playability.
        if kind == .dailyVideo || result.item.reference.template == "U3" {
            guard result.sourceAvailable, result.originalURL != nil,
                  card.original_media?.source_verified != false else { return nil }
        }
        result.mediaSeconds = card.original_media?.duration_seconds?.value ?? card.duration_seconds?.value
        result.readingMinutes = card.reading_minutes?.value.flatMap { (1...600).contains($0) ? $0 : nil }
        if result.orderedReading {
            // A delivery category or a preview time is not evidence of a full article.
            // Count body paragraphs once, independent of heading visibility and links.
            let text = result.sections.map(\.body).joined(separator: "\n")
                .replacingOccurrences(of: #"\[([^\]]+)\]\(https?://[^\s)]+\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)https?://[^\s<>，。！？、）]+"#, with: "", options: .regularExpression)
            let units = text.filter { !$0.isWhitespace }.count
            let han = text.unicodeScalars.filter { $0.properties.isIdeographic }.count
            let words = text.split(whereSeparator: { $0.isWhitespace }).count
            let english = han == 0 || (han < units / 5 && words > han)
            let estimate = english ? Double(words) / 220 : Double(units) / 320
            let chapters = result.sections.filter { $0.role == "section" }
            let count = card.structuredReading ? Set(chapters.compactMap(\.sectionID)).count
                : chapters.filter { $0.title != nil }.count
            let complete = card.structuredReading || card.long_form?.sections?.isEmpty == false
            result.item.fullLength = complete && (3...5).contains(count) &&
                (english ? estimate >= 2.5 : han >= 800)
            if units > 0 { result.readingMinutes = max(1, Int(estimate.rounded())) }
        }
#if !NURI_PUBLIC
        result.item.shelfMinutes = result.readingMinutes
        if result.item.shelfMinutes == nil, result.item.shelfAudio, !result.bodyText.isEmpty {
            let rate = language.code == "en" ? 1050.0 : 350.0
            result.item.shelfMinutes = max(1, Int(ceil(Double(result.bodyText.count) / rate)))
        }
#endif
        let locales = kind == .personalized ? [card.preferred_locale, card.locale] : [card.locale]
        result.item.contentLanguage = locales.compactMap { $0 }
            .first { ["en", "zh-CN", "zh-TW"].contains($0) }
        let origin = result.originalURL ?? result.links.first?.url
        let prose = result.sections.map(\.body).joined(separator: "\n")
        result.item.contentFingerprint = ForYouItem.fingerprint(reference: result.item.reference, sourceURL: origin,
                                                               summary: result.item.summary, body: prose)
        result.item.published = Self.stamp(card.push_published_at) ?? Self.stamp(card.published_at)
        if result.item.published != nil {
            result.item.hasPublicationTime = true
        } else if let day = card.day, Self.dateOnly(day) {
            result.item.publicationDay = day
        }
        if kind == .dailyPost || kind == .personalized {
            result.readAloudText = card.read_aloud_text
            if kind == .dailyPost { result.podcastScript = card.podcast_script }
        }
        result.item.hasNarration = result.narration(mode: .article, fallbackLocale: language.code) != nil
        result.item.hasPodcast = result.narration(mode: .podcast, fallbackLocale: language.code) != nil
        if result.sourceAvailable {
            var sources = Set(result.links.map { ForYouItem.sourceKey($0.url) })
            if let url = safeURL(card.source_url) { sources.insert(ForYouItem.sourceKey(url)) }
            if let original = result.originalURL { sources.insert(ForYouItem.sourceKey(original)) }
            result.item.readingSources = sources
            if result.item.image == nil && !card.structuredReading {
                if result.item.reference.template == "U3", let original = result.originalURL {
                    result.item.image = result.links.first { $0.url == original }?.thumbnail
                } else {
                    result.item.image = result.sections.lazy.compactMap { $0.images.first }.first
                }
            }
            // Resolve only the originating page. Secondary citations are never substituted for article photos.
            if kind == .localActivity || kind == .dailyVideo || result.item.reference.template == "U3" {
                result.item.previewPage = result.links.first?.url
            } else if !card.structuredReading, let page = safeURL(card.source_url), result.links.contains(where: { $0.url == page }) {
                result.item.previewPage = page
            }
        } else {
            result.item.image = nil
            result.item.previewPage = nil
            result.links = []
            for index in result.sections.indices {
                result.sections[index].links = []
                result.sections[index].images = []
                result.sections[index].figures = []
            }
        }
        return result
    }

    private func decodeArticle(_ card: ForYouWireCard, kind: ForYouKind, context: ForYouReference?) -> ForYouArticle? {
        guard let id = ForYouReference.optionalID(card.id),
              card.isMock != true, card.is_mock != true, card.withdrawn != true, card.retracted != true,
              !["draft", "needs_sources", "needs_review", "needs_assets", "ready_for_review", "rejected", "pending"].contains(card.status?.lowercased() ?? ""),
              !["expired", "withdrawn", "unavailable", "removed", "retracted", "blocked"].contains(card.status ?? ""),
              !["expired", "withdrawn", "unavailable"].contains(card.resource_status ?? "") else { return nil }
        var ref = context ?? reference(card, kind: kind, id: id)
        guard card.status != "permission_denied", card.validEdition, ref.itemID == id, ref.kind == kind,
              ref.edition == nil || ref.edition == card.edition,
              card.prepared_content_set_id?.isEmpty != false || card.prepared_content_set_id == ref.contentSetID,
              card.content_category == nil || ref.category == nil || card.content_category == ref.category,
              ref.template == nil || (card.template ?? card.push_template ?? ref.template) == ref.template
        else { return nil }
        ref.edition = card.edition
        if ref.kind == .personalized && ref.template == nil { ref.template = card.template ?? card.push_template }
        if kind == .personalized, card.original_media?.kind == "podcast", card.recall == nil, ref.template != "U7" { ref.template = "U3" }
        let image = safeURL(card.image_url) ?? safeURL(card.thumbnail_url)
        let source = clean(card.source_label) ?? clean(card.publisher)
        if kind == .dailyPost || (kind == .personalized && (ref.template ?? "U2") == "U2") {
            guard card.isPublishableReader else { return nil }
        }
        if card.structuredReading {
            let daily = kind == .dailyPost
            let template = card.push_template ?? card.template
            guard daily || kind == .personalized, let template,
                  template == "U2" || (daily && template == "U1"),
                  card.template == nil || card.template == template,
                  (template == "U1" ? ["visual_steps", "quick_tip"] : ["experience", "synthesis"]).contains(card.subtype ?? ""),
                  daily || (ref.template == "U2" && card.recall == nil &&
                            (card.recommendation_id == nil || card.recommendation_id == ref.recommendationID)),
                  !["urgent_suppressed", "consent_required", "unavailable"].contains(card.resource_status ?? ""),
                  !["urgent_suppressed", "consent_required", "unavailable"].contains(card.research_status ?? ""),
                  card.source_status == nil || card.source_status == "available",
                  let title = clean(card.title, limit: 360) ?? clean(card.headline, limit: 360) else { return nil }
            if template == "U2" { ref.template = template }
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: nil, image: nil, source: source))
        }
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
            if var caution = section(card.caution), !takeaways.isEmpty {
                caution.role = "caution"
                takeaways.append(caution)
            }
            let long = sections(card.long_form?.sections)
            let fullSections = long.isEmpty ? sections(card.sections) : long
            guard !links.isEmpty, summary != nil || !takeaways.isEmpty || !fullSections.isEmpty else { return nil }
            let cover: URL?
            if let origin = dailyPostURL(card.source_url), let host = origin.host?.lowercased() {
                if host == "facebook.com" || host.hasSuffix(".facebook.com") || host == "fb.com" {
                    cover = socialThumbnail(card.thumbnail_url) ?? socialThumbnail(card.image_url)
                } else { cover = image }
            } else { cover = nil }
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary, image: cover, source: source),
                                 sections: takeaways.isEmpty || (ref.template == "U2" && !fullSections.isEmpty)
                                     ? fullSections : takeaways, links: links)
        case .dailyVideo:
            guard let title = clean(card.display_title, limit: 360) ?? clean(card.title, limit: 360),
                  let videoID = card.video_id, videoID.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil,
                  let video = verifiedYouTube(card.source_url, id: videoID) else { return nil }
            let points = clean(card.key_points)
            let synopsis = clean(card.summary)
            let summary = synopsis ?? points
            var guide = sections(card.sections ?? card.long_form?.sections)
            if let version = card.guide_source_version {
                guard !version.isEmpty, card.guide_scope == "description", let id = card.primary_source_id,
                      card.edition != nil, let points, let synopsis,
                      let source = card.source_index?.first(where: { $0.source_id == id }),
                      source.source_version == version, source.url == card.source_url,
                      let blocks = card.blocks, blocks.count == 2 else { return nil }
                let index = Dictionary(grouping: card.citations ?? [], by: { $0.key ?? "" })
                for (block, check) in zip(blocks, [("guide", points), ("summary", synopsis)]) {
                    guard let key = block.key, block.kind == check.0, clean(block.text) == check.1,
                          block.source_ids == [id], block.citation_ids?.count == 1,
                          let ref = block.citation_ids?.first, let rows = index[ref], rows.count == 1,
                          let citation = rows.first, citation.scope == "description",
                          citation.block_id == key, citation.source_id == id,
                          citation.source_version == version, citation.anchor == card.source_url else { return nil }
                }
            }
            if guide.isEmpty, let points, synopsis != nil, synopsis != points {
                guide = [.init(title: nil, body: points)]
            }
            return ForYouArticle(item: ForYouItem(reference: ref, title: title, summary: summary,
                image: safeURL(card.original_media?.cover_url) ?? image ?? URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"), source: clean(card.channel)),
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
        let headline = clean(card.title, limit: 360)
        let delivery = clean(card.delivery_title, limit: 360)
        let guide = reference.template == nil || reference.template == "U2"
        let reviewed = (card.resources ?? []).first {
            $0.kind == "article" && $0.display_allowed != false && $0.displayAllowed != false &&
            ($0.status == nil || $0.status == "available") && safeURL($0.url) != nil
        }
        let concrete = card.headline_source == "category_fallback" ? clean(reviewed?.title, limit: 360) : nil
        let title = guide ? (concrete ?? headline ?? delivery) : (delivery ?? headline)
        guard let title,
              !unavailable.contains(card.resource_status ?? ""), !unavailable.contains(card.research_status ?? ""),
              card.recommendation_id == nil || card.recommendation_id == reference.recommendationID else { return nil }
        let summary = clean(card.summary, limit: 1100)
        var source = source
        var links = sources((card.sources ?? []) + (card.resources ?? []), fallback: nil, title: nil)
        var details = sections(card.sections)
        if (guide || details.isEmpty) && reference.template != "U7" && card.recall == nil {
            let chapters = sections(card.long_form?.sections)
            if !chapters.isEmpty { details = chapters }
        }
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
            if let original = card.original_media, original.kind == "podcast", original.source_verified == true,
               let url = safeURL(original.url), let episode = clean(original.title), let publisher = clean(original.publisher) {
                // Keep the host distinct from the show name. Both values must
                // come from the verified episode, never another citation.
                source = clean(original.host) ?? clean(original.author) ?? publisher
                let cover = safeURL(original.cover_url) ?? links.first(where: { $0.url == url })?.thumbnail ?? image
                links = [.init(title: episode, url: url, publisher: publisher, thumbnail: cover)] + links.filter { $0.url != url }
            } else { links = [] }
        }
        if details.isEmpty {
            if card.is_dynamic_research_card != true, let body = clean(card.body, limit: 24_000), body != summary {
                details += body.components(separatedBy: "\n\n").compactMap { section($0) }
            }
            details += (card.resources ?? []).prefix(16).compactMap { resource in
                guard let url = safeURL(resource.url), links.contains(where: { $0.url == url }) else { return nil }
                return section(clean(resource.chinese_guide) ?? resource.description, title: resource.title)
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
            guard item.display_allowed != false, item.displayAllowed != false,
                  !["withdrawn", "retracted", "removed", "expired", "pending", "unavailable", "permission_denied"].contains(item.status ?? ""),
                  let url = validate(item.url), seen.insert(url).inserted else { return nil }
            return .init(title: clean(item.title) ?? clean(item.label), url: url,
                         publisher: clean(item.publisher), thumbnail: safeURL(item.thumbnail_url) ?? safeURL(item.image_url), kind: item.kind)
        }
        if verified.isEmpty, values?.isEmpty != false, let url = validate(fallback) { return [.init(title: title, url: url)] }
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

    fileprivate static func stamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        let parser = ISO8601DateFormatter()
        let needsOffset = value.range(of: "(?:Z|[+-][0-9]{2}:[0-9]{2})$", options: .regularExpression) == nil
        let normalized = needsOffset ? value + "Z" : value
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: normalized) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: normalized)
    }

    fileprivate static func dateOnly(_ value: String) -> Bool {
        guard value.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return false }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withFullDate]
        guard let date = parser.date(from: value) else { return false }
        return parser.string(from: date) == value
    }
}

private struct P01PublicImage: Sendable {
    let url: URL
    let generated: Bool
    let alt, credit: String
    let expiresAt: Date
    let cacheKey: String
    var isCurrent: Bool { Date() < expiresAt }
}

private struct P01PublicPage: Sendable {
    var cards: [ForYouPublicGuide] = []
    var items: [ForYouPublicGuide] = []
    var nextExpiry: Date? {
        let now = Date()
        var earliest: Date?
        for guide in cards + items {
            let dates: [Date?] = [guide.validUntil, guide.cover?.expiresAt, guide.thumbnail?.expiresAt]
            for case let date? in dates where date > now && date < (earliest ?? .distantFuture) {
                earliest = date
            }
        }
        return earliest
    }
}

private struct ForYouPublicGuide: Sendable {
    let url: URL
    let title: String
    let subtitle: String?
    let cover, thumbnail: P01PublicImage?
    let version: String?
    let validUntil: Date
    let isActivity: Bool
    var isCurrent: Bool {
        Date() < validUntil && cover?.isCurrent != false && thumbnail?.isCurrent != false
    }

    struct Feed: Decodable, Sendable {
        let contract, category, locale, card_order: String?
        let state, ranking_basis: String
        let popularity_available: Bool
        let cards, items: [Entry]?
    }

    // Isolate bad rows without relaxing the checks on their remaining fields.
    struct Entry: Decodable, Sendable {
        let row: Row?
        init(from decoder: Decoder) { row = try? Row(from: decoder) }
    }

    struct Row: Decodable, Sendable {
        let id, locale, category, push_template, content_version, video_id: String?
        let title, summary, publisher, source_url, reading_kind, reviewed_at: String?
        let valid_until, starts_at, ends_at, image_url, thumbnail_url: String?
        let status, source_status, review_status, audience, risk_level: String?
        let display_allowed, public_display_allowed, requires_auth, preview, withdrawn, retracted: Bool?
        let is_mock, isMock, publishable, registration_open, online, visual_required: Bool?
        let user_id, household_id, family_id: String?
        let cover, thumbnail: Asset?

        var available: Bool {
            (status == nil || status == "available") && (source_status == nil || source_status == "available") &&
            (review_status == nil || review_status == "approved") &&
            (audience == nil || audience == "general") && (risk_level == nil || risk_level == "low") &&
            display_allowed != false && public_display_allowed != false && requires_auth != true &&
            preview != true && withdrawn != true && retracted != true && is_mock != true && isMock != true &&
            publishable != false && user_id == nil && household_id == nil && family_id == nil
        }
    }

    struct Asset: Decodable, Sendable {
        let url, asset_id, cache_key, slot, source_slot, origin, license, alt, credit, source_url, expires_at: String
        let status, review_status: String
        let generated, display_allowed, requires_auth: Bool
        let public_display_allowed, preview, withdrawn, retracted, is_mock, isMock: Bool?
        let role, content_version, user_id, household_id, family_id: String?

        var permitted: Bool {
            guard status == "available", review_status == "approved", display_allowed,
                  public_display_allowed != false, !requires_auth, preview != true,
                  withdrawn != true, retracted != true, is_mock != true, isMock != true,
                  user_id == nil, household_id == nil, family_id == nil else { return false }
            if generated { return origin == "ai_generated" && license == "nuri_generated" }
            return origin == "original" && ["licensed", "owned", "cc_by", "cc0"].contains(license)
        }
    }
}

private struct PreviousEnvelope: Decodable, Sendable {
    let state: String?
    struct Row: Decodable, Sendable {
        let kind, id, day: String
        let is_history: Bool
        let content_version, playback_mode: String?
        let card: ForYouWireCard
    }
    struct Entry: Decodable, Sendable {
        let value: Row?
        init(from decoder: Decoder) { value = try? Row(from: decoder) }
    }
    let category, day: String
    let items: [Entry]
}

private struct ForYouEnvelope: Decodable, Sendable {
    let retry_after_s: Int?
    var pollDelay: Int { max(5, min(30, retry_after_s ?? 5)) }
    let day: String?
    let feed_request_id: String?
    let generated_at: String?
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
    private struct Row: Decodable {
        let value: ForYouDelivery?
        init(from decoder: Decoder) { value = try? ForYouDelivery(from: decoder) }
    }
    let items: [ForYouDelivery]
    let malformed: Bool
    private enum CodingKeys: CodingKey { case items }
    init(from decoder: Decoder) throws {
        let rows = try decoder.container(keyedBy: CodingKeys.self).decode([Row].self, forKey: .items)
        items = rows.compactMap(\.value)
        malformed = items.count != rows.count
    }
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
    let sourceId, source_id, canonicalUrl, canonical_url, sourceVersion, source_version: String?
    let author, description, status: String?
    let displayAllowed, display_allowed: Bool?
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
    let read_aloud_text, podcast_script: String?
    let content_id, content_version: String?
    var edition: PushEdition? { PushEdition(content_id, content_version) }
    var validEdition: Bool { (content_id == nil && content_version == nil) || edition != nil }
    let concern: String?
    let format: String?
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
        let source_id: String?
        let duration_seconds: PushTimeHint?
        let kind: String?
        let source_verified: Bool?
        let url: String?
        let title: String?
        let publisher: String?
        let host: String?
        let author: String?
        let cover_url: String?
    }

    let id: String?
    let kind: String?
    let title: String?
    let headline: String?
    let headline_source: String?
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
    let topic_label: String?
    let topic_title: String?
    let is_editor_pick: Bool?
    let prepared_content_set_id: String?
    // Editorial cards use camelCase. Adapt at the wire boundary so the
    // deployed source_index / snake_case format keeps its original meaning.
    let subtype: String?
    var structuredReading: Bool {
        // Older enrichment can preserve a producer subtype while rebuilding
        // the blocks. Recognize an explicit legacy layout, never a broken
        // editorial article with lost evidence or missing mandatory pictures.
        if let blocks, !blocks.isEmpty, source_index != nil,
           blocks.allSatisfy({ $0.block_id != nil && $0.blockId == nil && $0.visualRequired == nil &&
                               $0.visual_required == nil && $0.section_id == nil && $0.sectionId == nil &&
                               $0.heading == nil && $0.kind != "step" }) {
            if subtype == "quick_tip" && blocks.contains(where: { $0.kind == "takeaway" }) && takeaway_block_ids != nil { return false }
            if ["experience", "synthesis"].contains(subtype ?? ""),
               blocks.first?.kind == "summary", sections?.isEmpty == false { return false }
        }
        if ["visual_steps", "quick_tip", "experience", "synthesis"].contains(subtype ?? "") { return true }
        return blocks?.contains { $0.blockId != nil || $0.section_id != nil || $0.visual_required != nil || $0.kind == "step" } == true &&
            ["U1", "U2"].contains(template ?? push_template ?? "")
    }
    struct Block: Decodable, Sendable {
        let block_id, blockId, section_id, sectionId: String?
        let title, heading, kind: String?
        let text: String
        let source_ids, sourceIds, citation_ids, citationIds, asset_ids, assetIds: [String]?
        let visualRequired, visual_required: Bool?
        var key: String? { blockId ?? block_id }
    }
    struct Citation: Decodable, Sendable {
        let citation_id, citationId, block_id, blockId, source_id, sourceId: String?
        let source_version, sourceVersion, anchor, note, review_status, reviewStatus: String?
        let scope: String?
        var key: String? { citationId ?? citation_id }
    }
    let cover_asset_id, publication_status, art_contract, visual_policy: String?
    let preview, publishable: Bool?
    var isPublishableReader: Bool {
        preview != true && publishable != false && (publication_status == nil || publication_status == "published")
    }
    let primary_source_id: String?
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
        let expires_at: String?
        let asset_id, assetId, url, source_id, sourceId, alt, role, caption, origin, cache_key: String?
        let status, review_status, reviewStatus: String?
        let display_allowed, displayAllowed, is_mock, isMock: Bool?
        let xywh: [Int]?
        let block_id, blockId, content_id, content_version: String?
        let ai_generated, aiGenerated, generated, requires_auth: Bool?
        let license, source_url, source_title: String?
        struct Crop: Decodable, Sendable {
            let x, y, width, height: Int
            var pixels: [Int] { [x,y,width,height] }
        }
        let crop: Crop?

        func belongs(to edition: PushEdition?, block: String?) -> Bool {
            (block_id == nil || block_id == block) && (blockId == nil || blockId == block) &&
                (content_id == nil || content_id == edition?.id) &&
                (content_version == nil || content_version == edition?.version)
        }

        var displayable: Bool {
            is_mock != true && isMock != true &&
            displayAllowed != false && display_allowed != false &&
            (reviewStatus == nil || reviewStatus == "approved") &&
            (review_status == nil || review_status == "approved") &&
            (status == nil || status == "available")
        }
        var key: String? { assetId ?? asset_id }
    }
    let assets: [Asset]?
    let source_status: String?
    let status: String?
    let guide_scope, guide_source_version: String?
    let withdrawn: Bool?
    let retracted: Bool?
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

    func audience(_ language: ForYouLanguage) -> String? {
        let seconds = end.timeIntervalSince(start)
        guard sameDay, seconds > 0, seconds.truncatingRemainder(dividingBy: 60) == 0 else { return age }
        let minutes = Int(seconds / 60)
        let duration = language.copy("\(minutes) min", "\(minutes) 分钟", "\(minutes) 分鐘")
        // Some providers already include a localized duration in the audience field.
        if let age, age.range(of: #"(?i)(?<![0-9])\#(minutes)\s*(?:分钟|分鐘|min(?:ute)?s?\b)"#,
                              options: .regularExpression) != nil {
            return age
        }
        return [age, duration].compactMap { $0 }.joined(separator: " · ")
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
    let showPoster: (UIImage) -> Void
    let presentationChanged: (Bool) -> Void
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
        .onChange(of: presenting) { presentationChanged($0) }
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

    private func artwork(radius: CGFloat) -> some View {
        Button { if let poster { showPoster(poster) } } label: {
            PushArtwork(primary: article.item.shelfImage, page: article.item.previewPage, purpose: article.item.artworkPurpose, edition: article.item.reference.edition, sessionCover: article.item.sessionCover, expiresAt: article.item.coverExpiry,
                        onImage: { poster = $0 })
                .saturation(article.item.hasEnded() ? 0 : 1)
                .clipShape(RoundedRectangle(cornerRadius: radius)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(poster == nil)
        .accessibilityLabel(c("View image", "查看配图", "查看配圖"))
        .accessibilityIdentifier("push-poster")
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
                    Text([article.venue?.name, event.audience(language)].compactMap { $0 }.joined(separator: "\n"))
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
                Text(article.item.title).font(NuriTheme.font(32, bold: true)).fixedSize(horizontal: false, vertical: true)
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

private enum ForYouRepeatMode {
    case once, playlist, single

    var symbol: String {
        switch self {
        case .once: return "arrow.right.to.line"
        case .playlist: return "repeat"
        case .single: return "repeat.1"
        }
    }

    func cycled(inAlbum _: Bool) -> Self {
        switch self {
        case .once: return .playlist
        case .playlist: return .single
        case .single: return .once
        }
    }

    enum Selection: Equatable { case keep, wait(String), close }

    static func afterEdit(current: String, trackIDs: [String]) -> Selection {
        guard let first = trackIDs.first else { return .close }
        return trackIDs.contains(current) ? .keep : .wait(first)
    }

    func nextIndex(after index: Int, count: Int) -> Int? {
        guard (0..<count).contains(index) else { return nil }
        switch self {
        case .single: return index
        case .playlist: return (index + 1) % count
        case .once: return index + 1 < count ? index + 1 : nil
        }
    }
}

#if !NURI_PUBLIC
// One short-lived part, held only by this presentation. Revalidate the freshly
// fetched content, locale and voice before handing it to the audio assembler.
private struct ForYouNarrationLead {
    let id: String
    let grant: AlphaVoiceGrant
    let locale: String
    let digest: SHA256.Digest
    let part: AlphaNarrationPart
    let obtained: Date

    func matches(_ key: String, text: String, locale: String, grant: AlphaVoiceGrant) -> Bool {
        id == key && self.grant == grant && self.locale == locale &&
            (0..<300).contains(Date().timeIntervalSince(obtained)) && digest == SHA256.hash(data: Data(text.utf8))
    }
}
#endif

private struct ForYouNarrationPlayer: View {
    let initial: ForYouArticle
    let initialMode: AlphaAPI.NarrationMode
    let today: [ForYouItem]
    let userID: String
    let service: ForYouService
    let albumID: String?
    let albumOldestFirst: Bool
    let onUnauthorized: () -> Void
    let onClose: () -> Void

    @Environment(\.scenePhase) private var phase
    @State private var picking: ForYouItem?
    @State private var albumTracks: [ForYouItem] = []
    @State private var currentOldest: Bool?
    @State private var saved: Set<String> = []
    @State private var modeOverride: ForYouRepeatMode?
    @State private var awaitingPlay = false
    @State private var closed = false
#if !NURI_PUBLIC
    @State private var activeGrant: AlphaVoiceGrant?
    @State private var lead: ForYouNarrationLead?
    // Only actual selections enter this cache. The detail and video summary
    // endpoints may record a delivery or generate text, even on GET.
    @State private var opened: [String: (article: ForYouArticle, date: Date)] = [:]
#endif

    // A list repeats only after the listener explicitly chooses repeat.
    private var mode: ForYouRepeatMode { modeOverride ?? .once }
    private var isSaved: Bool { saved.contains(item.reference.link().key) }
    private var repeatLabel: String {
        switch mode {
        case .once: return language.copy("Play once", "顺序播放一次", "順序播放一次")
        case .playlist: return language.copy("Repeat playlist", "列表循环", "列表循環")
        case .single: return language.copy("Repeat one", "单集循环", "單集循環")
        }
    }

    @StateObject private var playback = ForYouNarrationPlayback()
    @State private var discovered: [ForYouItem] = []
    @State private var selectionID: String?
    @State private var advanced = false
    @State private var retry = 0

    private var language: ForYouLanguage { service.language }
    private var entries: [ForYouItem] {
        if albumID != nil { return albumTracks }
        var keys = Set<String>()
        // Keep the feed order even when playback starts on the second or later item.
        let queue = today + discovered
        let ordered = queue.contains { $0.id == initial.item.id } ? queue : [initial.item] + queue
        return ordered.map { $0.id == initial.item.id ? initial.item : $0 }
            .filter { ($0.canListen || ($0.id == initial.item.id && initialMode == .podcast && $0.hasPodcast == true))
                && $0.reference.template != "U6" && $0.reference.template != "U7" && keys.insert($0.id).inserted }
    }
    private var item: ForYouItem {
        let selected = selectionID ?? initial.item.id
        return entries.first { $0.id == selected } ?? entries.first ?? initial.item
    }

    private func narrationMode(_ track: ForYouItem) -> AlphaAPI.NarrationMode {
        track.reference.sameEdition(as: initial.item.reference) ? initialMode : .article
    }

    private func audioKey(_ track: ForYouItem) -> String {
        track.reference.playbackKey + ":" + narrationMode(track).rawValue
    }

    private var requestID: String {
        if closed || awaitingPlay || entries.isEmpty { return "idle" }
        return audioKey(item) + ":" + String(retry)
    }

    private var following: ForYouItem? {
        let queue = entries
        guard let i = queue.firstIndex(where: { $0.id == item.id }),
              let j = mode.nextIndex(after: i, count: queue.count), j != i else { return nil }
        return queue[j]
    }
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

    @State private var scrubbing = false
    @State private var scrubTime: Double = 0
    @State private var durations: [String: Double] = [:]
    @StateObject private var playerMemory = ScrollMemory()
    @State private var showFailure = false

    private var elapsed: Double { scrubbing ? scrubTime : playback.position }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 24) {
                    artwork(item, radius: 0)
                        .frame(width: geometry.size.width * 478 / 402, height: geometry.size.width * 565 / 402)
                        .frame(width: geometry.size.width).clipped()
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.65),
                                                    .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    VStack(spacing: 24) {
                        VStack(spacing: 8) {
                            ZStack {
                                ForEach(entries) { entry in
                                    playerTitle(entry).hidden().accessibilityHidden(true)
                                }
                                playerTitle(item).accessibilityAddTraits(.isHeader)
                            }.frame(maxWidth: .infinity)
                            Text(item.displayLabel(language) + " · " + narrationLabel)
                                .font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                                .foregroundColor(NuriTheme.secondary)
                        }
                        progress
                        controls
                        playlist
                    }.padding(.horizontal, 24).padding(.bottom, 40)
                }.frame(width: geometry.size.width)
                    .background(ScrollActivityProbe(memory: playerMemory) { _ in })
            }
            .ignoresSafeArea(.container, edges: .top)
            .background(Color(red: 243 / 255, green: 229 / 255, blue: 214 / 255).ignoresSafeArea())
            .foregroundColor(NuriTheme.ink)
            .overlay(alignment: .topTrailing) {
                Button(action: close) {
                    NuriIcon(name: "xmark", size: 16).frame(width: 44, height: 44).background(GlassLens())
                }.buttonStyle(StableButtonStyle()).padding(.trailing, NuriMetrics.pageInset).padding(.top, 8)
                    .accessibilityLabel(language.copy("Close and return to article", "关闭听力模式，返回推文", "關閉聽力模式，返回推文"))
                    .accessibilityIdentifier("push-player-close")
            }
#if !NURI_PUBLIC
            .overlay(alignment: .topLeading) {
                Button { picking = item } label: {
                    NuriIcon(name: isSaved ? "bookmark.fill" : "bookmark")
                        .frame(width: 44, height: 44).background(GlassLens())
                }.buttonStyle(StableButtonStyle()).padding(.leading, NuriMetrics.pageInset).padding(.top, 8)
                    .disabled(entries.isEmpty)
                    .accessibilityLabel(isSaved ? language.copy("Manage saved post", "管理当前推文收藏", "管理目前推文收藏") :
                                        language.copy("Save current post", "收藏当前推文", "收藏目前推文"))
                    .accessibilityIdentifier("savePlaying")
            }
            .onChange(of: picking?.id) { playerMemory.setSuspended($0 != nil) }
            .sheet(item: $picking, onDismiss: syncShelf) { captured in
                PushShelfPicker(userID: userID, item: captured, service: service,
                                onUnauthorized: unauthorized, onChanged: { syncShelf() })
            }
#endif
            .alert(language.copy("Narration unavailable", "朗读暂不可用", "朗讀暫不可用"), isPresented: $showFailure) {
                Button(language.copy("Try again", "重试", "重試")) { retry += 1 }
                Button(language.copy("Close", "关闭", "關閉"), role: .cancel, action: close)
            } message: {
                if let reason = playback.failureMessage { Text(reason) }
            }
            .accessibilityAction(.escape, close)
        }
        .accessibilityIdentifier("alpha-push-player")
        .onAppear {
            playerMemory.setSuspended(false)
            playerMemory.restore()
            syncShelf()
        }
        .onChange(of: albumOldestFirst) { order in
            currentOldest = order
            syncShelf()
        }
        .onChange(of: albumID) { _ in close() }
        .onChange(of: userID) { _ in close() }
        .onChange(of: service.token) { _ in close() }
        .onChange(of: service.aiAllowed) { _ in close() }
        .onChange(of: phase) { state in if state == .active { syncShelf() } }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            syncShelf()
        }
        .task(id: requestID) {
            guard !Task.isCancelled, !closed, !awaitingPlay, !entries.isEmpty else { return }
            await loadSelected()
        }
        .task {
            if albumID == nil && today.isEmpty {
                let found = await service.availableNarrationItems(userID)
                if !Task.isCancelled && !closed { discovered = found }
            }
        }
#if !NURI_PUBLIC
        .task(id: prefetchID) { await prefetchNext() }
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in
            lead = nil
            opened.removeAll()
            durations.removeAll()
            if activeGrant != nil { close() }
        }
#endif
        .onChange(of: playback.failed) { failed in showFailure = failed }
        .onChange(of: playback.duration) { duration in
            if duration > 0 && !playback.partial { durations[audioKey(item)] = duration }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            playback.interrupt()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  raw == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            playback.interrupt()
        }
        .onDisappear { playerMemory.setSuspended(true); tearDown() }
    }

    private func tearDown() {
        closed = true
        playback.stop()
#if !NURI_PUBLIC
        activeGrant = nil
        lead = nil
        opened.removeAll()
#endif
    }

    private func close() {
        guard !closed else { return }
        tearDown()
        onClose()
    }

    private func unauthorized() {
        guard !closed else { return }
        close()
        onUnauthorized()
    }

    private func syncShelf() {
        guard !closed else { return }
        let keys = Set(ForYouHistory.read(userID: userID).saved.map { $0.reference.link().key })
        if saved != keys { saved = keys }
#if !NURI_PUBLIC
        guard let albumID else { return }
        let tracks = ShelfStore.tracks(userID: userID, albumID: albumID, oldestFirst: currentOldest ?? albumOldestFirst)
            .map { $0.reference.sameEdition(as: initial.item.reference) ? initial.item : $0 }
        let selected = selectionID ?? initial.item.id
        let ids = tracks.map(\.id)
        if albumTracks.map({ audioKey($0) }) != tracks.map({ audioKey($0) }) {
            albumTracks = tracks
            let retained = Set(tracks.map { audioKey($0) })
            opened = opened.filter { retained.contains($0.key) }
        }
        switch ForYouRepeatMode.afterEdit(current: selected, trackIDs: ids) {
        case .keep: break
        case .close: close()
        case .wait(let first):
            // Removing the current item must not start unrelated audio.
            awaitingPlay = true
            advanced = false
            playback.stop()
            activeGrant = nil
            lead = nil
            showFailure = false
            selectionID = first
        }
#endif
    }

    private func artwork(_ track: ForYouItem, radius: CGFloat) -> some View {
        PushArtwork(primary: track.shelfImage, page: track.previewPage, purpose: track.artworkPurpose, edition: track.reference.edition, sessionCover: track.sessionCover, expiresAt: track.coverExpiry)
            .clipShape(RoundedRectangle(cornerRadius: radius))
    }

    private func playerTitle(_ entry: ForYouItem) -> some View {
        Text(entry.title.replacingOccurrences(of: "\n", with: ""))
            .font(NuriTheme.font(24, bold: true)).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var progress: some View {
        VStack(spacing: 0) {
            Slider(value: Binding(get: { elapsed }, set: { scrubTime = $0 }),
                   in: 0...max(playback.duration, 1), onEditingChanged: { editing in
                if editing { scrubTime = playback.position }
                else { playback.seek(scrubTime) }
                scrubbing = editing
            })
            .tint(NuriTheme.title)
            .onChange(of: playback.duration == 0) { if $0 { scrubbing = false } }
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
                Text(playback.partial ? "–:––" : clockLabel(playback.duration))
            }.font(NuriTheme.font(12)).monospacedDigit().foregroundColor(NuriTheme.secondary)
        }
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button(action: playback.changeSpeed) {
                Text(String(format: "%g×", playback.rate)).font(NuriTheme.font(16))
                    .lineSpacing(NuriMetrics.bodyLineSpacing).monospacedDigit().frame(width: 52, height: 44)
            }
            .accessibilityLabel(language.copy("Playback speed", "播放速度", "播放速度"))
            .accessibilityValue(String(format: "%g×", playback.rate))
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
            Button { modeOverride = mode.cycled(inAlbum: albumID != nil) } label: {
                NuriIcon(name: mode.symbol, size: 24).frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
            }.accessibilityLabel(repeatLabel)
                .accessibilityHint(language.copy("Tap to change", "点按切换", "點按切換"))
                .accessibilityIdentifier("push-player-repeat")
        }.buttonStyle(StableButtonStyle())
    }

    private var playlist: some View {
        VStack(spacing: 6) {
            HStack {
                Text(language.copy("Playlist", "播放列表", "播放清單")).font(NuriTheme.font(14, bold: true))
                    .lineSpacing(NuriMetrics.captionLineSpacing)
                Spacer()
                Button { step(-1) } label: {
                    Image(systemName: "backward.end.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(language.copy("Previous track", "上一篇", "上一篇"))
                    .accessibilityIdentifier("push-player-previous").disabled(entries.count < 2)
                Button { step(1) } label: {
                    Image(systemName: "forward.end.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(language.copy("Next track", "下一篇", "下一篇"))
                    .accessibilityIdentifier("push-player-next").disabled(entries.count < 2)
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
                    Text(entry.displayLabel(language))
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
                Text(durations[audioKey(entry)].map(clockLabel) ?? "–:––")
            }.font(NuriTheme.font(12)).monospacedDigit().fixedSize()
        }
        .padding(12).frame(minHeight: 76)
        .background(selected ? NuriTheme.title.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 18))
        .contentShape(Rectangle()).multilineTextAlignment(.leading)
    }

    private func step(_ offset: Int) {
        let queue = entries
        guard let i = queue.firstIndex(where: { $0.id == item.id }), queue.count > 1 else { return }
        changeTrack(queue[(i + queue.count + offset) % queue.count].id, automatic: false)
    }

    private func changeTrack(_ id: String, automatic: Bool) {
        guard !closed, entries.contains(where: { $0.id == id }) else { return }
        playback.stop()
#if !NURI_PUBLIC
        activeGrant = nil
#endif
        advanced = automatic
        awaitingPlay = false
        selectionID = id
    }

    private func togglePlayback() {
        if awaitingPlay || playback.failed {
            awaitingPlay = false
            advanced = false
            retry += 1
        } else { playback.toggle() }
    }

    private func advance(from target: ForYouItem) {
        guard !closed, audioKey(target) == audioKey(item) else { return }
        syncShelf()
        guard !closed, !awaitingPlay else { return }
        let queue = entries
        guard let i = queue.firstIndex(where: { $0.id == target.id }),
              let next = mode.nextIndex(after: i, count: queue.count) else { return }
        if next == i { playback.restart() }
        else { changeTrack(queue[next].id, automatic: true) }
    }

    private func articleForPlayback(_ target: ForYouItem) async throws -> ForYouArticle? {
        if target.reference.sameEdition(as: initial.item.reference) {
#if !NURI_PUBLIC
            // Before reusing even a single preloaded part, recheck this
            // owner's access. Recheck after a failed rendering attempt too.
            if initial.readAloudText != nil || initial.podcastScript != nil, lead?.id == audioKey(target) || retry > 0 {
                return try await service.detail(target.reference)
            }
#endif
            return initial
        }
        return try await service.detail(target.reference)
    }

#if !NURI_PUBLIC
    private var prefetchID: String {
        // Do not send the next title to ElevenLabs before it is selected.
        guard service.aiAllowed, activeGrant?.voice == .marin, !closed, phase == .active, playback.playing, playback.neural == true,
              !playback.partial, let next = following, opened[audioKey(next)] != nil else { return "idle" }
        return requestID + ">" + audioKey(next)
    }

    @MainActor private func prefetchNext() async {
        guard !Task.isCancelled else { return }
        let identity = prefetchID
        guard identity != "idle", let next = following else {
            if lead?.id != audioKey(item) { lead = nil }
            return
        }
        guard let grant = activeGrant else { return }
        if lead?.id == audioKey(next) && lead?.grant == grant { return }
        lead = nil
        do {
            // Rapid track changes should not trigger speculative synthesis.
            try await Task.sleep(nanoseconds: 650_000_000)
            guard identity == prefetchID, let cached = opened[audioKey(next)],
                  (0..<300).contains(Date().timeIntervalSince(cached.date)),
                  let script = cached.article.narration(mode: narrationMode(next), fallbackLocale: language.code) else { return }
            try Task.checkCancellation()
            let (text, locale, edition) = script
            // A single prefetched part is reusable only for an unbroken request.
            guard text.unicodeScalars.count <= (edition == nil ? AlphaSegmentPlayer.proseLimit : 24_000) else { return }
            try grant.validate(token: service.token)
            let part = try await AlphaAPI().downloadNarrationPart(text: text, locale: locale, voice: grant.voice, part: 0,
                                                                 token: service.token, edition: edition, grant: grant)
            try Task.checkCancellation()
            try grant.validate(token: service.token)
            guard identity == prefetchID, activeGrant == grant else { return }
            lead = ForYouNarrationLead(id: audioKey(next), grant: grant, locale: locale,
                                       digest: SHA256.hash(data: Data(text.utf8)), part: part, obtained: .now)
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled && !closed && identity == prefetchID { unauthorized() }
        } catch {
            // An optional prefetch must never interrupt the current track.
        }
    }
#endif

    @MainActor private func loadSelected() async {
        let target = item
        let allowBackground = advanced
#if !NURI_PUBLIC
        activeGrant = nil
#endif
        let preparation = playback.beginPreparing()
        let title = target.title.replacingOccurrences(of: "\n", with: "")
        @MainActor func valid() -> Bool {
            !Task.isCancelled && !closed && !awaitingPlay && target.reference.sameEdition(as: item.reference) &&
                playback.isPreparing(preparation)
        }
        do {
#if !NURI_PUBLIC
            guard service.aiAllowed else { throw AlphaVoiceError.declined }
            let grant = try await AlphaVoiceAccess.shared.authorize(token: service.token)
            guard valid() else { return }
            try grant.validate(token: service.token)
            activeGrant = grant
#endif
            guard let article = try await articleForPlayback(target),
                  let script = article.narration(mode: narrationMode(target), fallbackLocale: language.code) else {
                if valid() { playback.fail() }
                return
            }
            guard valid() else { return }
            let (text, locale, edition) = script
#if !NURI_PUBLIC
            try grant.validate(token: service.token)
            playback.requireVoiceOnResume(grant, service: service, reference: article.item.reference,
                                          text: text, locale: locale, edition: edition)
            let selectedVoice = grant.voice
            if selectedVoice == .marin && article.item.reference.sameEdition(as: target.reference) {
                opened[audioKey(target)] = (article, .now)
            }
            if opened.count > 8, let oldest = opened.min(by: { $0.value.date < $1.value.date })?.key {
                opened.removeValue(forKey: oldest)
            }
            let cached = lead?.matches(audioKey(target), text: text, locale: locale, grant: grant) == true ? lead?.part : nil
            lead = nil
            let generated = try await service.narrationFile(text, locale: locale, grant: grant, edition: edition, cached: cached) { part in
                guard valid(), (try? grant.validate(token: service.token)) != nil else { return }
                playback.preview(part, title: title, allowBackground: allowBackground)
            }
            guard valid(), (try? grant.validate(token: service.token)) != nil else {
                try? FileManager.default.removeItem(at: generated)
                if valid() { playback.fail() }
                return
            }
#else
            let selectedVoice = AlphaVoice.marin
            let generated: URL? = nil
#endif
            playback.prepare(text, language: locale == "en" ? "en-US" : locale, voice: selectedVoice, generated: generated,
                             title: title, allowBackground: allowBackground, onEnd: { advance(from: target) })
        } catch AlphaAPIError.unauthorized {
            if valid() { unauthorized() }
        } catch {
            if valid() { playback.fail(error, language: language) }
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

    @Published private(set) var partial = false
    private var previewPart: AlphaNarrationPart?
    private var pausedByUser = false
    private var atPartBoundary = false
    private var previewStarted = false
    private var resumePosition: TimeInterval = 0

    private var player: AVAudioPlayer?
#if NURI_PUBLIC
    private var job: ForYouNarrationRender?
#endif
    private var audioFile: URL?
    private var timer: Timer?
    private var audioBeforeListening: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var commands: [(MPRemoteCommand, Any, Bool)] = []
    private var previousNowPlaying: [String: Any]?
    private var previousSkipIntervals: (forward: [NSNumber], backward: [NSNumber])?
    private var didFinish: (() -> Void)?
    private var preparationID: UUID?
#if !NURI_PUBLIC
    private var validateResume: (() async throws -> Void)?
    private var resumeTask: Task<Void, Never>?
    private var resumeID = UUID()

    func requireVoiceOnResume(_ grant: AlphaVoiceGrant, service: ForYouService, reference: ForYouReference,
                              text: String, locale: String, edition: AlphaAPI.NarrationEdition?) {
        let digest = SHA256.hash(data: Data(text.utf8))
        validateResume = {
            try grant.validate(token: service.token)
            _ = try await AlphaVoiceAccess.shared.refresh(token: service.token)
            try grant.validate(token: service.token)
            if let edition {
                try await service.validatePlayback(reference, edition: edition, locale: locale, digest: digest)
                try grant.validate(token: service.token)
            }
        }
    }

    private func cancelResume() {
        resumeID = UUID()
        resumeTask?.cancel()
        resumeTask = nil
    }
#endif
    var finished: Bool { !partial && !loading && duration > 0 && position >= duration && !playing }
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

    private(set) var failureMessage: String?

    func fail(_ error: Error? = nil, language: ForYouLanguage? = nil) {
        stop()
        if let error {
            if case AlphaAPIError.http(409, _) = error {
                failureMessage = language?.copy("This edition changed. Reopen the article to listen.",
                    "内容版本已更新，请重新打开文章再听。", "內容版本已更新，請重新開啟文章再聽。")
            }
#if !NURI_PUBLIC
            if let voiceError = error as? AlphaVoiceError { failureMessage = voiceError.localizedDescription }
            if case AlphaAPIError.http(422, _) = error {
                failureMessage = language?.copy("The service cannot read this edition in full. Please try again later.",
                    "语音服务暂时无法完整朗读这个版本，请稍后再试。", "語音服務暫時無法完整朗讀這個版本，請稍後再試。")
            }
            if case AlphaAPIError.http(429, _) = error {
                failureMessage = language?.copy("The voice service is busy. Please try again later.",
                    "语音服务繁忙，请稍后再试。", "語音服務繁忙，請稍後再試。")
            }
#endif
        }
        failed = true
    }

    func interrupt() {
        setPlaying(false)
    }

    func preview(_ part: AlphaNarrationPart, title: String, allowBackground: Bool) {
        guard preparationID != nil, loading, player == nil, part.count > 1 else { return }
        previewPart = part
        partial = true
        neural = true
        loading = false
        install(part.file, title: title, allowBackground: allowBackground)
    }

    func prepare(_ content: String, language: String, voice: AlphaVoice, generated: URL?, title: String, allowBackground: Bool,
                 onEnd: @escaping () -> Void) {
        didFinish = onEnd
        if partial {
            // The finished file starts with the exact samples already played.
            // Preserve pause, seek and speed across the handoff.
            let ended = atPartBoundary || (previewStarted && !pausedByUser && player?.isPlaying == false)
            let wasPlaying = playing || ended
            resumePosition = ended ? duration : max(position, player?.currentTime ?? 0)
            previewStarted = false
            if !wasPlaying { pausedByUser = true }
            stopTimer()
            player?.delegate = nil
            player?.stop()
            player = nil
            previewPart = nil
            partial = false
            atPartBoundary = false
            playing = false
            loading = true
        }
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
#else
        // A missing recording must not silently select a device voice.
        fail()
#endif
    }

    private func install(_ url: URL, title: String, allowBackground: Bool) {
        if !partial { audioFile = url }
        do {
            let audio = AVAudioSession.sharedInstance()
            if audioBeforeListening == nil {
                audioBeforeListening = (audio.category, audio.mode, audio.categoryOptions)
                try audio.setCategory(.playback, mode: .spokenAudio)
                try audio.setActive(true)
            }
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.delegate = self
            audioPlayer.enableRate = true
            audioPlayer.rate = rate
            audioPlayer.numberOfLoops = 0
            player = audioPlayer
            duration = audioPlayer.duration
            let continued = resumePosition > 0
            if continued && resumePosition < duration { audioPlayer.currentTime = resumePosition }
            resumePosition = 0
            position = audioPlayer.currentTime
            if commands.isEmpty { installRemoteCommands(title) }
            else { updateNowPlaying() }
            if !pausedByUser && (continued || allowBackground || UIApplication.shared.applicationState == .active) {
                if !audioPlayer.play() { fail(); return }
                if partial { previewStarted = true }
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
        setPlaying(false)
        seek(0)
        setPlaying(true)
    }

    func toggle() {
#if !NURI_PUBLIC
        if resumeTask != nil { setPlaying(false); return }
#endif
        setPlaying(!playing)
    }

    private func setPlaying(_ value: Bool) {
#if !NURI_PUBLIC
        if value {
            guard resumeTask == nil, let player, !player.isPlaying else { return }
            guard let validateResume, let preparationID else { fail(AlphaVoiceError.configuration); return }
            // Remote commands and the in-app controls share this gate. A full
            // file arriving during validation must stay paused until it passes.
            pausedByUser = true
            let request = UUID()
            resumeID = request
            resumeTask = Task { @MainActor [weak self] in
                do {
                    try await validateResume()
                    try Task.checkCancellation()
                    guard let self, self.resumeID == request, self.isPreparing(preparationID) else { return }
                    self.resumeTask = nil
                    self.applyPlaying(true)
                } catch {
                    guard let self, self.resumeID == request, self.isPreparing(preparationID) else { return }
                    self.fail(error is CancellationError ? AlphaVoiceError.configuration : error)
                }
            }
            return
        }
        cancelResume()
#endif
        applyPlaying(value)
    }

    private func applyPlaying(_ value: Bool) {
        pausedByUser = !value
        guard !atPartBoundary, let player else { return }
        if value, !player.isPlaying {
            if position >= duration {
                player.currentTime = 0
                position = 0
            }
            if !player.play() { fail(); return }
            if partial { previewStarted = true }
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
        if atPartBoundary && target < duration {
            atPartBoundary = false
            loading = false
            player.currentTime = target
            position = target
            setPlaying(!pausedByUser)
            return
        }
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
#if !NURI_PUBLIC
        cancelResume()
        validateResume = nil
#endif
        preparationID = nil
#if NURI_PUBLIC
        let old = job
        job = nil
        old?.cancel()
#endif
        stopTimer()
        player?.delegate = nil
        player?.stop()
        player = nil
        previewPart = nil
        previewStarted = false
        partial = false
        atPartBoundary = false
        pausedByUser = false
        resumePosition = 0
        failed = false
        failureMessage = nil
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
                if self.partial {
                    self.atPartBoundary = true
                    self.loading = true
                } else if !self.pausedByUser {
                    self.didFinish?()
                }
            } else {
                self.fail()
            }
        }
    }

    private func tick() {
        guard let player else { return }
        let wasPlaying = playing
        // AVAudioPlayer can reset its clock before its finish callback.
        // Only a seek, replay or new track may move the displayed position back.
        let nextPosition = min(duration, max(position, player.currentTime))
        if nextPosition != position { position = nextPosition }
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
        let itemID = preparationID
        let token = command.addTarget { [weak self] event in
            Task { @MainActor in
                guard let itemID, self?.isPreparing(itemID) == true else { return }
                action(event)
            }
            return .success
        }
        commands.append((command, token, enabled))
    }

    private func updateNowPlaying() {
        guard !commands.isEmpty else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info = center.nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyPlaybackDuration] = duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? rate : 0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = rate
        center.nowPlayingInfo = info
    }
}

#if NURI_PUBLIC
// Only channels without Alpha narration use local speech synthesis.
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

#endif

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

// Reserve one indivisible end-of-paragraph glyph. The real button stays above
// the reserved space, separate from the selectable text and its VoiceOver node.
private struct ReadingParagraph: View {
    let text: String
    let source: ForYouArticle.Source
    let count: Int
    let marker: String
    let label: String
    let onOpen: () -> Void

    @Environment(\.sizeCategory) private var sizeCategory
    @State private var preview: UIImage?
    @State private var previewURL: URL?

    private var initial: String {
        let host = source.url.host ?? ""
        let bare = host.lowercased().hasPrefix("www.") ? String(host.dropFirst(4)) : host
        for name in [source.publisher, bare, source.title].compactMap({ $0 }) {
            if let letter = name.first(where: { $0.isLetter || $0.isNumber }) {
                return String(String(letter).uppercased().prefix(1))
            }
        }
        return "↗"
    }

    var body: some View {
        let _ = sizeCategory
        let font = NuriTheme.platformFont(16)
        let thumbnail = source.thumbnail
        let icon = thumbnail == previewURL ? preview : nil
        Group {
            if count < 1 {
                Text(text).font(Font(font)).lineSpacing(NuriMetrics.readerBodySpacing).textSelection(.enabled)
            } else if #available(iOS 16.0, *) {
                InlineText(text: text, font: font, image: icon, initial: initial, count: count,
                           marker: marker, label: label, onOpen: onOpen)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(text).font(Font(font)).lineSpacing(NuriMetrics.readerBodySpacing)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Button(action: onOpen) {
                        HStack(spacing: 6) {
                            Group {
                                if let icon { Image(uiImage: icon).resizable().scaledToFill() }
                                else { Text(initial).font(.system(size: 12, weight: .semibold, design: .serif)) }
                            }.frame(width: 19, height: 19)
                                .background(Color(red: 218/255, green: 207/255, blue: 232/255)).clipShape(Circle())
                            Text("+\(count)").font(.system(size: 12))
                        }
                        .foregroundColor(Color(red: 115/255, green: 88/255, blue: 116/255))
                        .padding(.leading, 5).padding(.trailing, 9).frame(height: 25)
                        .background(Color(red: 1, green: 250/255, blue: 242/255), in: Capsule())
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier(marker).accessibilityLabel(label)
                }
            }
        }
        .task(id: count > 0 ? thumbnail : nil) {
            guard count > 0, let thumbnail else { previewURL = nil; preview = nil; return }
            let result = await PushMediaLoader.shared.image(primary: thumbnail, page: nil, purpose: .citation)
            guard !Task.isCancelled else { return }
            preview = result
            previewURL = thumbnail
        }
    }

    @available(iOS 16.0, *)
    private struct InlineText: UIViewRepresentable {
        let text: String
        let font: UIFont
        let image: UIImage?
        let initial: String
        let count: Int
        let marker: String
        let label: String
        let onOpen: () -> Void

        func makeUIView(context: Context) -> ParagraphView { ParagraphView(frame: .zero) }

        func updateUIView(_ view: ParagraphView, context: Context) {
            view.onOpen = onOpen
            view.button.accessibilityIdentifier = marker
            view.button.accessibilityLabel = label
            view.badge.text = initial
            view.photo.image = image
            view.badge.isHidden = image != nil
            view.setText(text, font: font, count: count)
        }

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: ParagraphView, context: Context) -> CGSize? {
            guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
            return uiView.measure(width)
        }
    }

    private final class ParagraphView: UIView {
        let button = UIButton(type: .custom)
        let badge = UILabel()
        let photo = UIImageView()
        var onOpen: (() -> Void)?
        private let capsule = UIView()
        private let number = UILabel()
        private let bodyView: UITextView
        private let storage: NSTextStorage
        private let manager: NSLayoutManager
        private let container: NSTextContainer
        private var previousFont: UIFont?
        private var pillWidth: CGFloat = 0
        private var attachmentTop: CGFloat = 0

        override init(frame: CGRect) {
            // An explicit TextKit 1 stack shares the very same glyph positions
            // for sizing, wrapping, selection and button placement.
            let storage = NSTextStorage()
            let manager = NSLayoutManager()
            let container = NSTextContainer(size: .zero)
            storage.addLayoutManager(manager)
            manager.addTextContainer(container)
            self.storage = storage
            self.manager = manager
            self.container = container
            bodyView = UITextView(frame: .zero, textContainer: container)
            super.init(frame: frame)
            container.widthTracksTextView = false
            container.heightTracksTextView = false
            container.lineFragmentPadding = 0
            bodyView.textContainerInset = .zero
            bodyView.contentInsetAdjustmentBehavior = .never
            bodyView.backgroundColor = .clear
            bodyView.isScrollEnabled = false
            bodyView.isEditable = false
            bodyView.isSelectable = true
            bodyView.isAccessibilityElement = true
            bodyView.accessibilityTraits = .staticText
            addSubview(bodyView)
            button.addTarget(self, action: #selector(openSources), for: .touchUpInside)
            button.isAccessibilityElement = true
            addSubview(button)
            accessibilityElements = [bodyView, button]

            capsule.backgroundColor = UIColor(red: 1, green: 250/255, blue: 242/255, alpha: 1)
            capsule.layer.cornerRadius = 12.5
            capsule.layer.borderWidth = 1
            capsule.layer.borderColor = UIColor(red: 144/255, green: 96/255, blue: 116/255, alpha: 0.05).cgColor
            capsule.isUserInteractionEnabled = false
            button.addSubview(capsule)
            badge.font = UIFont(name: "Georgia-Bold", size: 12) ?? .boldSystemFont(ofSize: 12)
            badge.textAlignment = .center
            badge.textColor = UIColor(red: 102/255, green: 71/255, blue: 123/255, alpha: 1)
            badge.backgroundColor = UIColor(red: 218/255, green: 207/255, blue: 232/255, alpha: 1)
            photo.contentMode = .scaleAspectFill
            for view in [badge as UIView, photo] {
                view.frame = CGRect(x: 5, y: 3, width: 19, height: 19)
                view.clipsToBounds = true
                view.layer.cornerRadius = 9.5
                capsule.addSubview(view)
            }
            number.font = .systemFont(ofSize: 12)
            number.textColor = UIColor(red: 115/255, green: 88/255, blue: 116/255, alpha: 1)
            capsule.addSubview(number)
        }

        required init?(coder: NSCoder) { return nil }

        @objc private func openSources() { onOpen?() }

        func setText(_ text: String, font: UIFont, count: Int) {
            let value = "+\(count)"
            guard bodyView.accessibilityLabel != text || previousFont != font || number.text != value else { return }
            previousFont = font
            number.text = value
            let width = ceil(number.intrinsicContentSize.width)
            number.frame = CGRect(x: 30, y: 0, width: width, height: 25)
            pillWidth = 30 + width + 9
            let gap = NSTextAttachment()
            gap.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
            gap.bounds = CGRect(x: 0, y: font.descender + (font.lineHeight - 25) / 2,
                                width: 6 + pillWidth, height: 25)
            attachmentTop = gap.bounds.maxY
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = NuriMetrics.readerBodySpacing
            paragraph.lineBreakMode = .byWordWrapping
            let result = NSMutableAttributedString(string: text + "\u{200B}")
            result.append(NSAttributedString(attachment: gap))
            result.addAttributes([.font: font, .foregroundColor: UIColor(NuriTheme.ink), .paragraphStyle: paragraph],
                                 range: NSRange(location: 0, length: result.length))
            storage.setAttributedString(result)
            bodyView.accessibilityLabel = text
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }

        func measure(_ width: CGFloat) -> CGSize {
            if container.size.width != width {
                container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            }
            manager.ensureLayout(for: container)
            return CGSize(width: width, height: ceil(manager.usedRect(for: container).maxY))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            bodyView.frame = bounds
            guard bounds.width > 0, storage.length > 0 else { return }
            _ = measure(bounds.width)
            let glyph = manager.glyphIndexForCharacter(at: storage.length - 1)
            guard glyph < manager.numberOfGlyphs else { return }
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let point = manager.location(forGlyphAt: glyph)
            let x = line.minX + point.x + 6
            let y = line.minY + point.y - attachmentTop
            button.frame = CGRect(x: x, y: y - 9.5, width: pillWidth, height: 44)
            capsule.frame = CGRect(x: 0, y: 9.5, width: pillWidth, height: 25)
        }
    }
}

private struct ReadingFigureView: View {
    let figure: ForYouArticle.Figure
    let fit: Bool
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        GeometryReader { size in
            ZStack {
                Color.white.opacity(0.45)
                if (figure.expiresAt ?? .distantFuture) <= Date() {
                    Text(figure.alt).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                } else if let name = figure.bundledPhoto {
                    Image(name).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
                } else if failed {
                    Label(figure.alt, systemImage: "photo")
                        .font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary).padding(12)
                } else { ProgressView().tint(NuriTheme.accent) }
            }.frame(width: size.size.width, height: size.size.height).clipped()
        }
        .task(id: figure.expiresAt) {
            guard let deadline = figure.expiresAt else { return }
            await waitForActivityEnd(deadline)
            guard !Task.isCancelled else { return }
            image = nil
            failed = true
        }
        .task(id: [figure.id, figure.edition?.cacheKey ?? "", figure.url.absoluteString, String(describing: figure.crop), String(describing: figure.expiresAt)]) {
            image = nil
            guard figure.bundledPhoto == nil, (figure.expiresAt ?? .distantFuture) > Date() else { return }
            failed = false
            if figure.privateRow != nil {
                image = figure.sessionImage.flatMap { UIImage(data: $0) }
                failed = image == nil
                return
            }
            let loaded = await PushMediaLoader.shared.image(primary: figure.url, page: nil, purpose: figure.crop == nil ? .cover : .sprite, edition: figure.edition)
            guard !Task.isCancelled, (figure.expiresAt ?? .distantFuture) > Date() else { return }
            if let rect = figure.crop {
                if let loaded, let cg = loaded.cgImage {
                    let pixels = rect.applying(CGAffineTransform(scaleX: loaded.scale, y: loaded.scale))
                    let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
                    if bounds.insetBy(dx: -0.5, dy: -0.5).contains(pixels),
                       let crop = cg.cropping(to: pixels.intersection(bounds)) { image = UIImage(cgImage: crop) }
                }
            } else { image = loaded }
            failed = image == nil
        }
    }
}

private struct ReadingGallery: View {
    let article: ForYouArticle
    let language: ForYouLanguage
    let close: () -> Void
    @State private var index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ article: ForYouArticle, selected: ForYouArticle.Figure, language: ForYouLanguage, close: @escaping () -> Void) {
        self.article = article
        self.language = language
        self.close = close
        _index = State(initialValue: article.figures.firstIndex { $0.id == selected.id } ?? 0)
    }

    var body: some View {
        let figures = article.figures
        if figures.indices.contains(index) {
            let figure = figures[index]
            let chapter = article.sections.first(where: { $0.figures.contains(where: { $0.id == figure.id }) })
            VStack(spacing: 12) {
                readerSheetTitle(language, chapter?.title ?? article.item.title, close: close)
                ScrollView(showsIndicators: false) {
                    TabView(selection: $index) {
                        ForEach(figures.indices, id: \.self) { i in
                            ReadingFigureView(figure: figures[i], fit: true)
                                .clipShape(RoundedRectangle(cornerRadius: 18)).tag(i)
                                .accessibilityLabel(figures[i].alt)
                        }
                    }.tabViewStyle(.page(indexDisplayMode: .never))
                        .aspectRatio(1.5, contentMode: .fit).accessibilityIdentifier("gallery")
                    Text(figure.galleryDescription)
                        .font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                if figures.count > 1 {
                    HStack {
                        Button(language.copy("Previous", "上一张", "上一張")) { move(-1, count: figures.count) }
                        Spacer()
                        Text("\(index + 1) / \(figures.count)").monospacedDigit().accessibilityIdentifier("imageCounter")
                        Spacer()
                        Button(language.copy("Next", "下一张", "下一張")) { move(1, count: figures.count) }
                    }.font(NuriTheme.font(15)).frame(minHeight: 44).foregroundColor(NuriTheme.accent)
                }
            }
            .padding(.horizontal, 22).padding(.top, 18)
            .background(ForYouColor.sourcePaper.ignoresSafeArea()).foregroundColor(NuriTheme.ink)
            .accessibilityAction(.escape, close)
            .modifier(PushSheetSize(height: 480))
        }
    }

    private func move(_ step: Int, count: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { index = (index + step + count) % count }
    }
}

private struct ReaderSourcesSheet: View {
    let links: [ForYouArticle.Source]
    let reference: ForYouReference
    let service: ForYouService
    var reading = false
    var paragraph = false
    let close: () -> Void
    @Environment(\.openURL) private var openURL
    private var language: ForYouLanguage { service.language }

    var body: some View {
        VStack(spacing: 8) {
            let title = paragraph
                ? language.copy("Paragraph sources", "本段参考来源", "本段參考來源")
                : language.copy("All sources", "全部参考来源", "全部參考來源")
            readerSheetTitle(language, reading ? title : language.copy("Sources", "参考来源", "參考來源") + " · \(links.count)") {
                close()
            }
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(Array(links.enumerated()), id: \.offset) { index, link in
                        if reading { Divider() }
                        Button {
                            openURL(paragraph ? (link.target ?? link.url) : link.url)
                            if reference.publicTopic != true && !reference.itemID.hasPrefix("p01_") {
                                Task { await service.record(reference, event: "external_resource_click") }
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                if reading { readingRecord(link) }
                                else {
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
                                }
                                Image(systemName: reading ? "arrow.up.right" : "chevron.right").font(.system(size: 16))
                                    .foregroundStyle(ForYouColor.action)
                            }
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(StableButtonStyle())
                        .accessibilityIdentifier("push.read.source." + String(index))
                    }
                }
            }
        }
        .padding(.horizontal, 24).padding(.top, 12)
        .background(ForYouColor.sourcePaper.ignoresSafeArea())
        .foregroundStyle(ForYouColor.ink).tint(ForYouColor.action)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("push-source-sheet")
    }

    private func readingRecord(_ link: ForYouArticle.Source) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if let thumb = link.thumbnail {
                    PushArtwork(primary: thumb, page: nil, purpose: .citation).frame(width: 20, height: 20).clipShape(Circle())
                } else {
                    Text(String((link.publisher ?? link.url.host ?? "↗").prefix(1)).uppercased())
                        .font(NuriTheme.font(12, bold: true)).foregroundColor(NuriTheme.accent)
                        .frame(width: 20, height: 20).background(NuriTheme.accent.opacity(0.15), in: Circle())
                }
                Text(link.label ?? link.title ?? link.url.host ?? language.copy("View source", "查看原文", "查看原文"))
                    .font(NuriTheme.font(16, bold: true))
            }
            Text([link.publisher ?? link.url.host, link.author].compactMap { $0 }.joined(separator: " · "))
                .font(NuriTheme.font(13)).foregroundColor(NuriTheme.secondary)
            if let title = link.title, link.label != nil && link.label != title { Text(title).font(NuriTheme.font(15)) }
            if paragraph {
                ForEach(link.notes, id: \.self) { Text($0).font(NuriTheme.font(13)).foregroundColor(NuriTheme.secondary) }
            }
        }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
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

enum PushMediaPurpose: String, Sendable { case citation, cover, event, sprite }

/// Display-only previews. Callers supply an approved asset or the exact, available
/// public source. Never use a private API session, cookies, authentication or an
/// account-specific URL to resolve a preview. No bytes are persisted or relayed.
actor PushMediaLoader {
    static let shared = PushMediaLoader()
    private struct Request: Hashable, Sendable {
        let primary: URL?
        let page: URL?
        let purpose: PushMediaPurpose
        let edition: PushEdition?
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

    func image(primary: URL?, page: URL?, purpose: PushMediaPurpose, edition: PushEdition? = nil, retryRequired: Bool = false) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let asset = PushMediaPolicy.checked(primary)
        let source = PushMediaPolicy.publicPage(page, purpose: purpose)
        guard asset != nil || source != nil else { return nil }
        let request = Request(primary: asset, page: source, purpose: purpose, edition: edition)
        let key = [purpose.rawValue, edition?.cacheKey ?? "", asset?.absoluteString ?? "", source?.absoluteString ?? ""]
            .joined(separator: "\n") as NSString
        let now = ProcessInfo.processInfo.systemUptime
        if let hit = images.object(forKey: key), hit.until > now { return hit.image }
        // A new required-image detail attempt may retry a transient failure.
        // Still coalesce in-flight requests and reuse hits. All previews keep their backoff.
        if !retryRequired, let until = failures[request], until > now { return nil }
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
        // xywh is expressed in the original raster. Keep this ratio on the
        // sprite only, so the same cached bitmap can back several distinct steps.
        if purpose == .sprite {
            let ratio = CGFloat(max(cg.width, cg.height)) / CGFloat(max(w, h))
            return UIImage(cgImage: cg, scale: ratio, orientation: .up)
        }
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
    var edition: PushEdition?
    var sessionCover: Data?
    var expiresAt: Date?
    var fit = false
    var onImage: ((UIImage?) -> Void)?
    var podcastName: String? = nil
    var podcastHost: String? = nil
    var fallbackAsset: String? = nil
    var artLabel: String? = nil
    var compactArt = false
    var artAlt: String? = nil
    @State private var content: UIImage?
    @State private var displayed: [String]?
    @Environment(\.scenePhase) private var phase
    @State private var retry = 0

    private var identity: [String] { [primary?.absoluteString ?? "", page?.absoluteString ?? "", purpose.rawValue, edition?.cacheKey ?? ""] }

    var body: some View {
        let id = identity
        let valid = expiresAt.map { $0 > Date() } ?? true
        let current: UIImage? = valid ? (sessionCover.flatMap { UIImage(data: $0) } ?? (displayed == id ? content : nil)) : nil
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
                } else if let fallbackAsset {
                    Image(fallbackAsset).resizable().scaledToFill()
                } else if purpose == .cover {
                    // A text-only guide has no photograph. Keep the title legible
                    // without assigning a stock illustration to an unrelated story.
                    LinearGradient(colors: [Color(red: 0.78, green: 0.63, blue: 0.67), NuriTheme.accent],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                } else {
                    Image("AlphaPushPlaceholder").resizable().scaledToFill()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier(current == nil ? "push-artwork-fallback" : "push-artwork-loaded")
        .accessibilityLabel(current != nil ? (artAlt ?? page?.host ?? primary?.host ?? "Nuri") : "Nuri")
        .overlay(alignment: .topLeading) {
            if current != nil || fallbackAsset?.hasPrefix("Explain") == true, let artLabel {
                Text(artLabel).font(NuriTheme.font(compactArt ? 9 : 11)).lineLimit(1).minimumScaleFactor(0.65)
                    .foregroundStyle(.white).padding(.vertical, 3).padding(.horizontal, 6)
                    .background(.black.opacity(0.62), in: Capsule())
                    .padding(.top, compactArt ? 4 : 58).padding(.horizontal, compactArt ? 4 : 16)
                    .allowsHitTesting(false)
            }
        }
        .task(id: expiresAt) {
            guard let expiresAt else { return }
            await waitForActivityEnd(expiresAt)
            guard !Task.isCancelled else { return }
            content = nil
            displayed = nil
            onImage?(nil)
            retry += 1
        }
        .task(id: id + [String(retry), String(describing: expiresAt)]) {
            guard valid else { return }
            if displayed == id && content != nil { return }
            displayed = nil
            content = nil
            onImage?(nil)
            guard sessionCover == nil, primary != nil || page != nil else { return }
            var loaded = await PushMediaLoader.shared.image(primary: primary, page: page, purpose: purpose, edition: edition)
            if loaded == nil {
                // A cold connection or a queue of thumbnails can exhaust the first
                // deadline. Retry once after the shared negative cache expires.
                do { try await Task.sleep(nanoseconds: 8_250_000_000) } catch { return }
                guard !Task.isCancelled, phase == .active, identity == id, (expiresAt ?? .distantFuture) > Date() else { return }
                loaded = await PushMediaLoader.shared.image(primary: primary, page: page, purpose: purpose, edition: edition)
            }
            guard !Task.isCancelled, identity == id, (expiresAt ?? .distantFuture) > Date() else { return }
            displayed = id
            content = loaded
            onImage?(loaded)
        }
        .onChange(of: phase) { if $0 == .active && content == nil { retry += 1 } }
    }
}


#if !NURI_PUBLIC
// MARK: - Saved pushes and delivery history
private extension ForYouItem {
    // Keep album membership tied to the server feedback identity.
    var shelfKey: String { reference.link().key }
    var shelfAudio: Bool {
        // A feedback-only row can lack a synopsis. Resolve its text on demand.
        !isBundled && reference.kind != .localActivity && reference.template != "U7" &&
            reference.template != "U6" && (hasNarration != false || canListen)
    }
    var hasArt: Bool { isBundled || sessionCover != nil || shelfImage != nil || previewPage != nil }
    var shelfTemplate: String {
        if let template = reference.template { return template }
        switch reference.kind {
        case .dailyVideo: return "U4"
        case .dailyPost: return "U1"
        case .personalized: return "U2"
        case .localActivity: return "U6"
        }
    }
    // The Lab uses named fixtures for its three layouts. Select the same
    // layouts from the live card's metadata without depending on fixture IDs.
    var shelfExcerpt: String? {
        guard (!hasArt || shelfTemplate == "U2" || shelfTemplate == "U7"),
              let text = summary?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != title else { return nil }
        return String(text.prefix(36))
    }
    var shelfPoster: Bool {
        guard hasArt else { return false }
        return shelfTemplate == "U4" || (shelfTemplate == "U1" && title.count <= 10 &&
            summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
    }
    func supplementing(from other: ForYouItem) -> ForYouItem {
        guard reference.sameEdition(as: other.reference),
              reference.edition != nil || (contentFingerprint != nil && contentFingerprint == other.contentFingerprint)
                || (title == other.title && contentFingerprint == nil && (summary == nil || summary == other.summary))
        else { return self }
        var result = self
        result.fullLength = fullLength ?? other.fullLength
        result.image = image ?? other.image
        result.previewPage = previewPage ?? other.previewPage
        result.summary = summary ?? other.summary
        result.hasNarration = hasNarration ?? other.hasNarration
        result.shelfMinutes = shelfMinutes ?? other.shelfMinutes
        return result
    }
}

private enum ShelfCover: Equatable, Codable {
    case preset(Int)
    case thumbnail(String)
}

private struct ShelfAlbum: Codable, Identifiable, Equatable {
    static let inbox = ShelfAlbum(id: "inbox", name: "未分类")
    let id: String
    var name: String
    var art: ShelfCover?
}

// Only per-account local fields live here. Saved/disliked/revisions stay in
// the original history, avoiding an independent second bookmark database.
private struct ShelfMetadata: Codable {
    var albums = [ShelfAlbum]()
    var membership = [String: String]()
    var savedAt = [String: Date]()

    mutating func clear(_ key: String) {
        membership[key] = nil
        savedAt[key] = nil
        for i in albums.indices where albums[i].art == .thumbnail(key) {
            albums[i].art = nil
        }
    }

    mutating func delete(_ id: String) {
        guard id != ShelfAlbum.inbox.id else { return }
        albums.removeAll { $0.id == id }
        membership = membership.filter { $0.value != id }
    }

    func contains(_ id: String) -> Bool {
        id == ShelfAlbum.inbox.id || albums.contains { $0.id == id }
    }

    func valid(_ name: String, editing: String?) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && title.count <= 24 &&
            !["未分类", "未分類", "Unsorted"].contains { $0.localizedCaseInsensitiveCompare(title) == .orderedSame } &&
            !albums.contains { $0.id != editing && $0.name.localizedCaseInsensitiveCompare(title) == .orderedSame }
    }
}

private extension ForYouHistory {
    @discardableResult
    mutating func pruneDeliveries(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let previous = deliveries,
              let start = calendar.date(byAdding: .day, value: -14, to: calendar.startOfDay(for: now)) else { return false }
        let kept = previous.filter { $0.seenAt >= start }
        guard previous.count != kept.count else { return false }
        deliveries = kept
        return true
    }

    mutating func rememberDeliveries(_ items: [ForYouItem], now: Date = Date(), calendar: Calendar = .current) {
        // In this collection seenAt always comes from sent_at. Never use the
        // separate feed's first-seen timestamps for delivery ordering or expiry.
        let combined = ((deliveries ?? []) + items).filter { $0.deliveryID != nil }.sorted {
            $0.seenAt == $1.seenAt ? ($0.deliveryID ?? "") < ($1.deliveryID ?? "") : $0.seenAt > $1.seenAt
        }
        var ids = Set<String>()
        deliveries = combined.filter { item in
            guard let id = item.deliveryID else { return false }
            return ids.insert(id).inserted
        }
        pruneDeliveries(now: now, calendar: calendar)
    }
}

private struct ShelfEntry: Identifiable {
    let content: ForYouItem
    let date: Date?
    let album: String
    var id: String { content.shelfKey }
}

private struct ShelfState {
    let albums: [ShelfAlbum]
    let entries: [ShelfEntry]
    let history: [ForYouItem]

    init(_ source: ForYouHistory) {
        let metadata = source.shelf ?? ShelfMetadata()
        albums = metadata.albums
        history = ForYouHistory.distinctDays(source.deliveries ?? [])
        var keys = Set<String>()
        let known = Dictionary((source.recent + (source.deliveries ?? [])).map { ($0.shelfKey, $0) },
                               uniquingKeysWith: { current, next in current.supplementing(from: next) })
        // Local moves never change savedAt. Retain server order for legacy
        // bookmarks without a reliable timestamp, including ties.
        let sorted = source.saved.sorted {
            (metadata.savedAt[$0.shelfKey] ?? .distantPast) > (metadata.savedAt[$1.shelfKey] ?? .distantPast)
        }
        entries = sorted.compactMap { saved in
            let key = saved.shelfKey
            guard keys.insert(key).inserted else { return nil }
            var item = saved
            if !item.isBundled, let other = known[key] {
                item = item.supplementing(from: other)
            }
            let id = metadata.membership[key].flatMap { metadata.contains($0) ? $0 : nil } ?? ShelfAlbum.inbox.id
            return ShelfEntry(content: item, date: metadata.savedAt[key], album: id)
        }
    }

    func items(in id: String, oldestFirst: Bool = false) -> [ForYouItem] {
        let list = entries.filter { $0.album == id }.map(\.content)
        return oldestFirst ? Array(list.reversed()) : list
    }
    func tracks(in id: String, oldestFirst: Bool = false) -> [ForYouItem] {
        items(in: id, oldestFirst: oldestFirst).filter(\.shelfAudio)
    }
}

@MainActor private final class ShelfStore: ObservableObject {
    let userID: String
    let service: ForYouService
    let onUnauthorized: () -> Void
    @Published private(set) var state: ShelfState
    @Published private(set) var busy = false
    @Published var failure: String?
    @Published var reader: ShelfReader?
    @Published var showingPicker = false
    var dates: ShelfDate { ShelfDate(language: language) }
    @Published var staleFeedback = false
    @Published var staleHistory = false
    private var submitTask: Task<Void, Never>?
    private var previousRequest: PushFeedbackRequest?
    private var feedbackID = UUID()
    private var historyID = UUID()
    var language: ForYouLanguage { service.language }

    init(userID: String, service: ForYouService, onUnauthorized: @escaping () -> Void) {
        self.userID = userID
        self.service = service
        self.onUnauthorized = onUnauthorized
        state = ShelfState(ForYouHistory.read(userID: userID))
    }
    static func isSaved(userID: String, item: ForYouItem) -> Bool {
        ForYouHistory.read(userID: userID).saved.contains { $0.shelfKey == item.shelfKey }
    }
    static func tracks(userID: String, albumID: String, oldestFirst: Bool) -> [ForYouItem] {
        ShelfState(ForYouHistory.read(userID: userID)).tracks(in: albumID, oldestFirst: oldestFirst)
    }
    func reload() { state = ShelfState(ForYouHistory.read(userID: userID)) }
    func cancel() {
        feedbackID = UUID()
        historyID = UUID()
        submitTask?.cancel()
        submitTask = nil
        busy = false
    }
    func refreshFeedback() async {
        let id = UUID()
        feedbackID = id
        do {
            let records = try await PushFeedbackClient(token: service.token).all()
            guard !Task.isCancelled, id == feedbackID else { return }
            var history = ForYouHistory.read(userID: userID)
            for record in records.reversed() { history.apply(record) }
            history.persist(userID: userID)
            staleFeedback = false
            reload()
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled, id == feedbackID { onUnauthorized() }
        } catch {
            if !Task.isCancelled, id == feedbackID { staleFeedback = true }
        }
    }
    func refreshHistory() async {
        let request = UUID()
        historyID = request
        reload()
        let known = ForYouHistory.read(userID: userID).knownDeliveries
        let response = await service.delivered(excluding: known)
        guard request == historyID, !Task.isCancelled else { return }
        switch response {
        case .history(let rows, let incomplete, let conversations):
            var history = ForYouHistory.read(userID: userID)
            history.rememberConversations(conversations)
            history.rememberDeliveries(rows)
            history.persist(userID: userID)
            staleHistory = incomplete
            reload()
        case .unauthorized: onUnauthorized()
        default: staleHistory = true
        }
    }

    var albums: [ShelfAlbum] { [.inbox] + state.albums }
    func album(_ id: String) -> ShelfAlbum? { albums.first { $0.id == id } }
    func entry(_ item: ForYouItem) -> ShelfEntry? { state.entries.first { $0.id == item.shelfKey } }
    func isSaved(_ item: ForYouItem) -> Bool { entry(item) != nil }
    func title(_ album: ShelfAlbum) -> String { album == .inbox ? label("未分类", "Unsorted") : album.name }
    func matches(_ album: ShelfAlbum, query: String) -> Bool {
        query.isEmpty || title(album).localizedCaseInsensitiveContains(query)
    }
    func label(_ chinese: String, _ english: String) -> String {
        if language.code == "en" { return english }
        if language.code == "zh-TW" { return chinese.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? chinese }
        return chinese
    }
    func count(_ n: Int) -> String { label("\(n) 篇", n == 1 ? "1 item" : "\(n) items") }
    func category(_ post: ForYouItem) -> String {
        switch post.shelfTemplate {
        case "U1": return label("短读", "Short read")
        case "U2": return post.fullLength == true ? label("长文", "Article") : post.displayLabel(language)
        case "U3": return label("播客", "Podcast")
        case "U4": return label("视频", "Video")
        case "U6": return label("活动", "Event")
        default: return post.displayLabel(language)
        }
    }
    func subtitle(_ post: ForYouItem) -> String {
        guard post.shelfAudio, let minutes = post.shelfMinutes else { return category(post) }
        return category(post) + " · " + label("\(minutes) 分钟", "\(minutes) min")
    }
    func caption(_ post: ForYouItem) -> String {
        (entry(post)?.date.map { dates.day($0) + " · " } ?? "") + category(post)
    }
    var conflict: String { label("状态已变化，请核对后重新选择。", "Changes detected. Review the latest list and choose again.") }

    private func edit(_ action: (inout ShelfMetadata) -> Bool) -> Bool {
        guard !busy, ForYouReference.validID(userID) else { return false }
        var history = ForYouHistory.read(userID: userID)
        var metadata = history.shelf ?? ShelfMetadata()
        guard action(&metadata) else { failure = conflict; reload(); return false }
        history.shelf = metadata
        history.persist(userID: userID)
        reload()
        return true
    }

    func valid(_ name: String, editing: String? = nil) -> Bool {
        ShelfMetadata(albums: state.albums).valid(name, editing: editing)
    }
    @discardableResult func putAlbum(name: String, art: ShelfCover?, editing: String? = nil) -> String? {
        let value = ShelfAlbum(id: editing ?? UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), art: art)
        let applied = edit { metadata in
            guard metadata.valid(name, editing: editing) else { return false }
            if let editing {
                guard let index = metadata.albums.firstIndex(where: { $0.id == editing }) else { return false }
                metadata.albums[index] = value
            } else { metadata.albums.insert(value, at: 0) }
            return true
        }
        return applied ? value.id : nil
    }
    func reorder(_ from: IndexSet, to: Int) {
        _ = edit { metadata in
            guard metadata.albums == state.albums else { return false }
            metadata.albums.move(fromOffsets: from, toOffset: to)
            return true
        }
    }
    func delete(_ id: String) {
        _ = edit { metadata in
            guard id != ShelfAlbum.inbox.id, metadata.contains(id) else { return false }
            metadata.delete(id)
            return true
        }
    }

    // An existing bookmark moves locally. Only transitions between saved
    // and unsaved submit feedback, never a second save for an album edit.
    func save(_ items: [ForYouItem], to target: String, done: @escaping () -> Void) {
        guard !busy, !items.isEmpty else { return }
        let history = ForYouHistory.read(userID: userID)
        let keys = Set(items.map(\.shelfKey))
        let saved = Set(history.saved.map(\.shelfKey))
        if saved.isSuperset(of: keys) {
            if edit({ metadata in
                guard metadata.contains(target) else { return false }
                for key in keys { metadata.membership[key] = target }
                return true
            }) { done() }
        } else if items.count == 1 && !isSaved(items[0]) && album(target) != nil {
            submit(items, target: target, done: done)
        } else { reload(); failure = conflict }
    }
    func remove(_ items: [ForYouItem], done: @escaping () -> Void = {}) {
        submit(items, target: nil, done: done)
    }

    private func submit(_ items: [ForYouItem], target: String?, done: @escaping () -> Void) {
        guard !busy, !items.isEmpty, ForYouReference.validID(userID) else { return }
        busy = true
        failure = nil
        let saving = target != nil
        submitTask = Task { @MainActor in
            defer { if !Task.isCancelled { busy = false; submitTask = nil } }
            for item in items {
                guard !Task.isCancelled else { return }
                let link = item.reference.link(language.code)
                let current = ForYouHistory.read(userID: userID)
                let revision = current.revisions?[link.key] ?? 0
                let saved = current.saved.contains { $0.shelfKey == link.key }
                guard saved != saving else {
                    if !saving { continue }
                    reload(); failure = conflict; return
                }
                if let target {
                    guard !item.hasEnded(), (current.shelf ?? ShelfMetadata()).contains(target) else {
                        reload()
                        failure = item.hasEnded() ? language.activityEnded : conflict
                        return
                    }
                }
                if item.isBundled {
                    var latest = current
                    latest.setBundled(item, album: target)
                    latest.persist(userID: userID)
                    continue
                }
                let action = saving ? "save" : "unsave"
                let request: PushFeedbackRequest
                if let prior = previousRequest, prior.action == action, prior.link.key == link.key, prior.revision == revision {
                    request = prior // Preserve the idempotency key after an ambiguous transport failure.
                } else { request = PushFeedbackRequest(link: link, action: action, revision: revision, reasons: nil) }
                previousRequest = request
                do {
                    let record = try await PushFeedbackClient(token: service.token).submit(request)
                    guard !Task.isCancelled else { return }
                    previousRequest = nil
                    var latest = ForYouHistory.read(userID: userID)
                    guard (latest.revisions?[link.key] ?? 0) <= record.revision else { reload(); failure = conflict; return }
                    latest.apply(record, known: item)
                    var moved = true
                    if let target, record.saved {
                        var metadata = latest.shelf ?? ShelfMetadata()
                        if metadata.savedAt[link.key] == nil { metadata.savedAt[link.key] = Date() }
                        if metadata.contains(target) { metadata.membership[link.key] = target }
                        else { moved = false }
                        latest.shelf = metadata
                    }
                    latest.persist(userID: userID)
                    reload()
                    guard moved, record.saved == saving else { failure = conflict; return }
                } catch AlphaAPIError.unauthorized {
                    if !Task.isCancelled { onUnauthorized() }
                    return
                } catch AlphaAPIError.http(409, let code) {
                    guard !Task.isCancelled else { return }
                    previousRequest = nil
                    await refreshFeedback()
                    if !Task.isCancelled {
                        failure = code == "PUSH_CONTENT_UNAVAILABLE"
                            ? label("来源暂不可用，本次操作未保存。", "This source is unavailable. The change was rejected.")
                            : conflict
                    }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    reload()
                    failure = label("部分更改未确认。请检查网络并重试。", "Some changes could not be confirmed. Check your connection and retry.")
                    return
                }
            }
            reload()
            done()
        }
    }
}

private enum ShelfRoute {
    case all, history, albums, album(String)
}

private struct ShelfReader: Identifiable {
    let item: ForYouItem
    var album: String?
    var ascending = false
    var id: String { item.shelfKey }
}

private struct PushShelf: View {
    @StateObject private var shelf: ShelfStore
    @Environment(\.dismiss) private var dismiss

    init(userID: String, service: ForYouService, onUnauthorized: @escaping () -> Void) {
        _shelf = StateObject(wrappedValue: ShelfStore(userID: userID, service: service, onUnauthorized: onUnauthorized))
    }

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                NavigationStack { ShelfHome(close: { dismiss() }) }
            } else {
                NavigationView { ShelfHome(close: { dismiss() }) }.navigationViewStyle(.stack)
            }
        }
        .environmentObject(shelf)
        .tint(NuriTheme.accent)
        .fullScreenCover(item: $shelf.reader, onDismiss: { shelf.reload() }) { route in
            let queue = route.album.map { shelf.state.tracks(in: $0, oldestFirst: route.ascending) } ?? []
            if let reading = route.item.p01Reading {
                P01ReadingView(reading: reading, service: shelf.service, autoplay: false,
                                onUnauthorized: shelf.onUnauthorized, onExit: { shelf.reader = nil })
            } else if let pick = route.item.localPick {
                PushLocalReader(pick: pick, service: shelf.service, autoplay: false,
                                onUnauthorized: shelf.onUnauthorized, onExit: { shelf.reader = nil })
            } else {
                ForYouDetail(userID: shelf.userID, item: route.item, service: shelf.service, today: queue,
                             albumID: route.album, albumOldestFirst: route.ascending,
                             onHistoryChanged: { shelf.reload() }, onExit: { shelf.reader = nil },
                             onUnauthorized: shelf.onUnauthorized)
            }
        }
        .task { await shelf.refreshFeedback() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in shelf.reload() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in shelf.reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in shelf.reload() }
        .onDisappear { shelf.cancel() }
    }
}

private struct PushShelfPicker: View {
    @StateObject private var shelf: ShelfStore
    let item: ForYouItem
    let onChanged: () -> Void

    init(userID: String, item: ForYouItem, service: ForYouService, onUnauthorized: @escaping () -> Void,
         onChanged: @escaping () -> Void) {
        _shelf = StateObject(wrappedValue: ShelfStore(userID: userID, service: service, onUnauthorized: onUnauthorized))
        self.item = item
        self.onChanged = onChanged
    }
    var body: some View {
        ShelfPicker(items: [item], done: onChanged)
            .environmentObject(shelf)
            .onDisappear { shelf.cancel(); onChanged() }
    }
}

private struct ShelfDestination: View {
    let route: ShelfRoute
    var body: some View {
        switch route {
        case .all: ShelfAll()
        case .history: ShelfHistory()
        case .albums: ShelfManagement()
        case .album(let id): ShelfDetail(id: id)
        }
    }
}

private struct ShelfScreen: ViewModifier {
    @EnvironmentObject private var shelf: ShelfStore
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(ForYouBackdrop(asset: "PushUnifiedBackdrop")).foregroundColor(NuriTheme.ink)
            .navigationBarBackButtonHidden(true).navigationBarHidden(true)
            .disabled(shelf.busy)
            .overlay { if shelf.busy { ProgressView().padding(18).shelfSurface(18) } }
            .alert(shelf.label("请检查收藏", "Check your bookmarks"), isPresented: Binding(
                get: { shelf.failure != nil && !shelf.showingPicker },
                set: { if !$0 { shelf.failure = nil } }
            )) { Button(shelf.label("好", "OK"), role: .cancel) {} } message: { Text(shelf.failure ?? "") }
    }
}

private struct ShelfDate {
    let language: ForYouLanguage
    func string(_ date: Date, _ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: language.code)
        f.dateFormat = format
        return f.string(from: date)
    }
    func label(_ date: Date) -> String { string(date, language.code == "en" ? "MMM d" : "M 月 d 日") }
    func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return language.copy("Today", "今天", "今天") }
        if Calendar.current.isDateInYesterday(date) { return language.copy("Yesterday", "昨天", "昨天") }
        return label(date)
    }
}

private struct ShelfArt: View {
    let item: ForYouItem
    var radius: CGFloat = 14
    var body: some View {
        ForYouCover(item: item)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct ShelfCoverArt: View {
    @EnvironmentObject private var shelf: ShelfStore
    let art: ShelfCover
    var radius: CGFloat = 14
    var body: some View {
        Group {
            if case .thumbnail(let key) = art, let item = shelf.state.entries.first(where: { $0.id == key })?.content {
                ShelfArt(item: item, radius: radius)
            } else if case .preset(let index) = art, (0..<9).contains(index) {
                Color.clear.overlay { Image("PushShelfCover\(index)").resizable().scaledToFill() }.clipped().accessibilityHidden(true)
            } else {
                Color.white.opacity(0.54).overlay(NuriIcon(name: "folder"))
            }
        }.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)).accessibilityHidden(true)
    }
}

private extension View {
    func shelfScreen() -> some View { modifier(ShelfScreen()) }
    func shelfSurface(_ radius: CGFloat = 28) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color(red: 1, green: 252/255, blue: 250/255).opacity(0.77))
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.white.opacity(0.56)))
                .shadow(color: Color(red: 89/255, green: 59/255, blue: 82/255).opacity(0.05), radius: 8, y: 4)
        }
    }
}

private struct ShelfIcon: View {
    let icon: String
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            NuriIcon(name: icon, size: 18).frame(width: 32, height: 32)
                .background(GlassLens()).frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(StableButtonStyle()).accessibilityLabel(label)
    }
}

private struct ShelfHeader<Trailing: View>: View {
    @EnvironmentObject private var shelf: ShelfStore
    let title: String
    var close = false
    var back: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        HStack(spacing: 6) {
            ShelfIcon(icon: close ? "xmark" : "chevron.left", label: close ? shelf.label("关闭", "Close") : shelf.label("返回", "Back")) { if let back { back() } else { dismiss() } }
            Text(title).font(NuriTheme.font(32, bold: true, serif: true)).foregroundColor(NuriTheme.title)
                .lineLimit(1).minimumScaleFactor(0.65)
            Spacer(minLength: 0)
            HStack(spacing: 0) { trailing() }.font(NuriTheme.font(16)).foregroundColor(NuriTheme.accent)
        }.padding(.horizontal, 12).frame(minHeight: 48)
    }
}

private struct ShelfSearch: View {
    @Binding var query: String
    let prompt: String
    var body: some View {
        HStack {
            NuriIcon(name: "magnifyingglass", size: 18)
            TextField(prompt, text: $query).submitLabel(.search)
            if !query.isEmpty { Button { query = "" } label: { NuriIcon(name: "xmark.circle.fill", size: 16) } }
        }.font(NuriTheme.font(16)).padding(.horizontal, 14).frame(height: 44)
            .background(NuriTheme.accent.opacity(0.08), in: Capsule())
    }
}

private struct ShelfHome: View {
    let close: () -> Void
    @EnvironmentObject private var shelf: ShelfStore
    @State private var search = false
    @State private var query = ""
    @State private var creating = false
    private var results: [ShelfEntry] {
        let posts = shelf.state.entries
        return query.isEmpty ? Array(posts.prefix(4)) : posts.filter { $0.content.title.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        VStack(spacing: 0) {
            ShelfHeader(title: shelf.label("我的收藏", "My bookmarks"), back: close) {
                ShelfIcon(icon: search ? "xmark" : "magnifyingglass", label: shelf.label("搜索", "Search")) { search.toggle(); query = "" }
                ShelfIcon(icon: "plus", label: shelf.label("新建合集", "New collection")) { creating = true }
            }
            ScrollView {
                VStack(spacing: 16) {
                    if shelf.staleFeedback {
                        Button(shelf.label("无法同步收藏，轻点重试", "Couldn’t sync bookmarks. Tap to retry.")) { Task { await shelf.refreshFeedback() } }
                            .font(NuriTheme.font(14)).foregroundColor(NuriTheme.accent)
                    }
                    if search { ShelfSearch(query: $query, prompt: shelf.label("搜索收藏和合集", "Search bookmarks and collections")).padding(.horizontal, 20) }
                    heading("folder", shelf.label("合集", "Collections"), shelf.label("编辑", "Edit"), .albums)
                        .padding(.bottom, -6)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(shelf.albums.filter { shelf.matches($0, query: query) }) { album in
                                let items = shelf.state.items(in: album.id)
                                NavigationLink(destination: ShelfDestination(route: .album(album.id))) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        ShelfAlbumCover(album: album, items: items).frame(width: 114, height: 88)
                                        Text(shelf.title(album)).font(NuriTheme.font(14, bold: true)).lineLimit(1).foregroundColor(NuriTheme.title).padding(.top, 3)
                                        Text(shelf.count(items.count)).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                                    }.frame(width: 114, alignment: .leading)
                                }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("album-" + album.id)
                            }
                        }.padding(.horizontal, 12)
                    }
                    heading("bookmark", query.isEmpty ? shelf.label("最近收藏", "Recently saved") : shelf.label("搜索结果", "Results"), shelf.label("查看全部", "See all"), .all).padding(.bottom, -3)
                    ShelfGrid(entries: results).padding(.horizontal, 12)
                    NavigationLink(destination: ShelfDestination(route: .history)) {
                        HStack(spacing: 10) {
                            NuriIcon(name: "clock.arrow.circlepath", size: 22)
                            Text(shelf.label("历史记录", "History")).font(NuriTheme.font(18, bold: true)).foregroundColor(NuriTheme.title)
                            Text(shelf.label("近 15 天", "Last 15 days")).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                            Spacer()
                            NuriIcon(name: "chevron.right", size: 16)
                        }.padding(.horizontal, 16).frame(minHeight: 58).shelfSurface(24)
                    }.buttonStyle(StableButtonStyle()).padding(.horizontal, 12).accessibilityIdentifier("pushHistory")
                }.padding(.top, 12).padding(.bottom, 22)
            }.modifier(InteractivePushKeyboard()).refreshable { await shelf.refreshFeedback() }
        }.shelfScreen().sheet(isPresented: $creating) { ShelfEditor() }
    }
    private func heading(_ symbol: String, _ text: String, _ link: String, _ route: ShelfRoute) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 18))
            Text(text).font(NuriTheme.font(20, bold: true))
            Spacer()
            NavigationLink(destination: ShelfDestination(route: route)) {
                HStack(spacing: 4) {
                    Text(link).font(NuriTheme.font(14))
                    if case .all = route { NuriIcon(name: "chevron.right", size: 14) }
                }.foregroundColor(NuriTheme.accent).frame(minHeight: 32)
            }
        }.foregroundColor(NuriTheme.title).padding(.horizontal, 24)
    }
}

private struct ShelfAlbumCover: View {
    let album: ShelfAlbum
    let items: [ForYouItem]
    var body: some View {
        HStack(spacing: 2) {
            if let art = album.art { ShelfCoverArt(art: art, radius: 0) }
            else if let first = items.first {
                ShelfArt(item: first, radius: 0)
                if items.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(Array(items.dropFirst().prefix(2))) { post in
                            ShelfArt(item: post, radius: 0)
                        }
                    }.frame(width: 37)
                }
            } else {
                Color.white.opacity(0.48).overlay(NuriIcon(name: album == .inbox ? "bookmark" : "folder"))
            }
        }.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct ShelfGrid: View {
    let entries: [ShelfEntry]
    @State private var picker: ForYouItem?
    @EnvironmentObject private var shelf: ShelfStore
    var body: some View {
        if entries.isEmpty {
            Text(shelf.label("暂无符合条件的收藏", "No matching bookmarks")).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                .frame(maxWidth: .infinity, minHeight: 130)
        } else {
            HStack(alignment: .top, spacing: 12) {
                column(0)
                column(1)
            }.sheet(item: $picker) { ShelfPicker(items: [$0]) }
        }
    }
    private func column(_ parity: Int) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(entries.enumerated().filter { $0.offset % 2 == parity }.map(\.element)) { item in
                let full = item.content.shelfPoster
                Button { shelf.reader = ShelfReader(item: item.content) } label: {
                    card(item, full)
                }.buttonStyle(StableButtonStyle())
                .overlay(alignment: .topTrailing) {
                    Menu {
                        Button(shelf.label("移至合集", "Move to collection")) { picker = item.content }
                        Button(shelf.label("取消收藏", "Remove bookmark"), role: .destructive) { shelf.remove([item.content]) }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 16)).foregroundColor(full ? .white : NuriTheme.secondary)
                            .frame(width: 40, height: 40).contentShape(Rectangle())
                    }.accessibilityLabel(shelf.label("收藏选项", "Bookmark options"))
                }
            }
        }.frame(maxWidth: .infinity)
    }
    @ViewBuilder private func card(_ entry: ShelfEntry, _ full: Bool) -> some View {
        let post = entry.content
        let date = (entry.date.map { shelf.dates.day($0) + " · " } ?? "") + shelf.category(post)
        if full {
            VStack(alignment: .leading, spacing: 4) {
                Spacer(minLength: 68)
                Text(date).font(NuriTheme.font(12))
                Text(post.title).font(NuriTheme.font(18, bold: true)).lineLimit(2).multilineTextAlignment(.leading)
            }.padding(12).frame(maxWidth: .infinity, minHeight: 152, alignment: .bottomLeading)
                .foregroundColor(.white)
                .background(LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: Color(red: 0.224, green: 0.106, blue: 0.157).opacity(0.04), location: 0.4),
                .init(color: Color(red: 0.224, green: 0.106, blue: 0.157).opacity(0.68), location: 1)
            ], startPoint: .top, endPoint: .bottom))
                .background(ShelfArt(item: post)).clipShape(RoundedRectangle(cornerRadius: 22))
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(date).font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                    .padding(.trailing, 24).padding(.top, 6).padding(.horizontal, 5)
                Text(post.title).font(NuriTheme.font(18, bold: true)).lineLimit(2)
                    .lineSpacing(2).foregroundColor(NuriTheme.title).padding(.horizontal, 5)
                if let summary = post.shelfExcerpt {
                    Text(summary).lineLimit(2).frame(minHeight: 42, alignment: .topLeading)
                        .font(NuriTheme.font(14)).lineSpacing(4).foregroundColor(NuriTheme.secondary).padding(5)
                } else if post.hasArt {
                    ShelfArt(item: post, radius: 16).frame(height: 126)
                }
            }.fixedSize(horizontal: false, vertical: true).padding(8)
                .frame(maxWidth: .infinity, alignment: .leading).shelfSurface(22).multilineTextAlignment(.leading)
        }
    }
}

private struct ShelfSort: View {
    @EnvironmentObject private var shelf: ShelfStore
    @Binding var ascending: Bool
    var body: some View {
        Menu {
            Button(shelf.label("最近收藏", "Recently saved")) { ascending = false }
            Button(shelf.label("最早收藏", "Oldest first")) { ascending = true }
        } label: {
            HStack { Text(ascending ? shelf.label("最早收藏", "Oldest first") : shelf.label("最近收藏", "Recently saved")); Image(systemName: "chevron.down") }
                .font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary).frame(minHeight: 36)
        }
    }
}

private struct ShelfAll: View {
    @EnvironmentObject var shelf: ShelfStore
    @State private var query = ""
    @State private var search = false
    @State private var ascending = false
    var body: some View {
        let items = shelf.state.entries.filter { query.isEmpty || $0.content.title.localizedCaseInsensitiveContains(query) }
        VStack {
            ShelfHeader(title: shelf.label("全部收藏", "All bookmarks")) {
                ShelfIcon(icon: search ? "xmark" : "magnifyingglass", label: shelf.label("搜索", "Search")) { search.toggle(); query = "" }
            }
            if search { ShelfSearch(query: $query, prompt: shelf.label("搜索收藏", "Search bookmarks")).padding(.horizontal, 20) }
            HStack {
                Text(shelf.count(items.count)).font(NuriTheme.font(14))
                Spacer()
                ShelfSort(ascending: $ascending)
            }.padding(.horizontal, 24)
            ScrollView {
                ShelfGrid(entries: ascending ? Array(items.reversed()) : items).padding(.horizontal, 12).padding(.bottom, 20)
            }.modifier(InteractivePushKeyboard())
        }.shelfScreen()
    }
}

private struct ShelfHistory: View {
    @EnvironmentObject private var shelf: ShelfStore
    @State private var query = ""
    @State private var search = false
    @State private var pick: ForYouItem?
    @State private var fetching = true
    @Environment(\.scenePhase) private var phase
    var body: some View {
        let rows = shelf.state.history.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
        let groups = Dictionary(grouping: rows) { Calendar.current.startOfDay(for: $0.seenAt) }
        VStack(alignment: .leading, spacing: 8) {
            ShelfHeader(title: shelf.label("历史记录", "History")) {
                ShelfIcon(icon: search ? "xmark" : "magnifyingglass", label: shelf.label("搜索历史", "Search history")) { search.toggle(); query = "" }
            }
            Text(shelf.label("仅保留近 15 天的推送", "Push notifications are kept for 15 days")).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary).padding(.horizontal, 24)
            if search { ShelfSearch(query: $query, prompt: shelf.label("搜索历史记录", "Search history")).padding(.horizontal, 20) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if shelf.staleHistory {
                        Button(shelf.label("无法同步推送，轻点重试", "Couldn’t sync notifications. Tap to retry.")) { Task { await shelf.refreshHistory() } }.padding()
                    } else if fetching && rows.isEmpty { ProgressView().padding() }
                    else if rows.isEmpty { Text(shelf.label("暂无推送记录", "No notifications")).padding() }
                    ForEach(groups.keys.sorted(by: >), id: \.self) { date in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(shelf.dates.day(date)).font(NuriTheme.font(20, bold: true)).foregroundColor(NuriTheme.title)
                                if Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date) {
                                    Text(shelf.dates.label(date)).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                                }
                            }.padding(.leading, 12)
                            VStack(spacing: 0) {
                                ForEach(groups[date] ?? [], id: \.historyRowID) { record in
                                    if record.id != groups[date]?.first?.id { Divider().padding(.leading, 84).padding(.trailing, 16) }
                                    historyRow(record)
                                }
                            }.shelfSurface()
                        }
                    }
                }.padding(12)
            }.modifier(InteractivePushKeyboard())
            .refreshable { await shelf.refreshHistory() }
        }.shelfScreen().task(id: phase) {
            guard phase == .active else { return }
            await shelf.refreshHistory()
            if !Task.isCancelled { fetching = false }
        }
            .sheet(item: $pick) { ShelfPicker(items: [$0]) }
    }
    private func historyRow(_ p: ForYouItem) -> some View {
        return HStack(spacing: 4) {
            Button { shelf.reader = ShelfReader(item: p) } label: {
                HStack(spacing: 12) {
                    ShelfArt(item: p).frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(p.title).font(NuriTheme.font(14, bold: true)).lineLimit(2)
                        Text(shelf.dates.string(p.seenAt, "HH:mm") + " · " + shelf.category(p))
                            .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(StableButtonStyle())
            CompactAction(icon: shelf.isSaved(p) ? "bookmark.fill" : "bookmark", label: shelf.label("管理收藏", "Manage bookmark")) { pick = p }
        }.padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 14)
    }
}

private struct SelectionMark: View {
    let selected: Bool
    var body: some View {
        Circle().strokeBorder(selected ? NuriTheme.accent : NuriTheme.secondary.opacity(0.6), lineWidth: 1.3)
            .background(Circle().fill(selected ? NuriTheme.accent : Color.clear))
            .overlay { if selected { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundColor(.white) } }
            .frame(width: 22, height: 22)
    }
}

private struct AlbumMark: View {
    @EnvironmentObject private var shelf: ShelfStore
    let album: ShelfAlbum
    var body: some View {
        if album != .inbox, let art = album.art {
            ShelfCoverArt(art: art, radius: 13)
        } else if album != .inbox, let item = shelf.state.items(in: album.id).first {
            ShelfArt(item: item, radius: 13)
        } else {
            RoundedRectangle(cornerRadius: 14).fill(NuriTheme.accent.opacity(0.10))
                .overlay(NuriIcon(name: album == .inbox ? "bookmark" : "folder"))
        }
    }
}

private struct ShelfPicker: View {
    @EnvironmentObject private var shelf: ShelfStore
    @Environment(\.dismiss) private var dismiss
    let items: [ForYouItem]
    var movingFrom: String? = nil
    var done: () -> Void = {}
    @State private var selection: String?
    @State private var query = ""
    @State private var creating = false
    @State private var created: String?
    private var saved: Bool { movingFrom == nil && items.count == 1 && shelf.isSaved(items[0]) }
    private var selected: String? { selection ?? (movingFrom == nil && items.count == 1 ? shelf.entry(items[0])?.album ?? ShelfAlbum.inbox.id : nil) }
    private func finish(_ id: String) {
        shelf.save(items, to: id) {
            done()
            dismiss()
        }
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(movingFrom != nil || items.count > 1 ? shelf.label("移至合集", "Move to collection") : shelf.label("收藏到", "Save to")).font(NuriTheme.font(24, bold: true, serif: true)).foregroundColor(NuriTheme.title)
                Spacer()
                Button(shelf.label("完成", "Done")) { if let id = selected, !items.isEmpty { finish(id) } }
                    .disabled(selected == nil || items.isEmpty).frame(minHeight: 44).accessibilityIdentifier("confirmSave")
            }.padding(.horizontal, 8)
            ShelfSearch(query: $query, prompt: shelf.label("搜索合集", "Search collections")).padding(.horizontal, 8)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(shelf.albums.filter { $0.id != movingFrom && shelf.matches($0, query: query) }) { album in
                        let checked = selected == album.id
                        Button { selection = album.id } label: {
                            HStack(spacing: 12) {
                                AlbumMark(album: album).frame(width: 46, height: 46)
                                Text(shelf.title(album)).font(NuriTheme.font(16, bold: checked)).lineLimit(2)
                                .foregroundColor(checked ? NuriTheme.accent : NuriTheme.ink)
                                Spacer()
                                SelectionMark(selected: checked)
                            }.padding(.horizontal, 12).frame(minHeight: 60)
                                .background(checked ? NuriTheme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 18))
                                .contentShape(Rectangle())
                        }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("pick-" + album.id)
                    }
                }
            }.modifier(InteractivePushKeyboard())
            if let failure = shelf.failure {
                Text(failure).font(NuriTheme.font(14)).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button { creating = true } label: { Label(shelf.label("新建合集", "New collection"), systemImage: "plus") }
                    .accessibilityIdentifier("createAlbumFromPost")
                Spacer()
                if saved {
                    Button(shelf.label("取消收藏", "Remove bookmark"), role: .destructive) { shelf.remove(items) { done(); dismiss() } }
                }
            }.frame(minHeight: 44).padding(.horizontal, 12)
        }.font(NuriTheme.font(16)).foregroundColor(NuriTheme.ink)
            .padding(.horizontal, 12).padding(.top, 20)
            .background(Color(red: 1, green: 0.97, blue: 0.97).ignoresSafeArea())
            .tint(NuriTheme.accent).modifier(PushSheetSize(height: 558))
            .interactiveDismissDisabled(shelf.busy)
            .disabled(shelf.busy)
            .overlay { if shelf.busy { ProgressView().padding(18).shelfSurface(18) } }
            .onAppear { shelf.showingPicker = true }
            .onDisappear { shelf.showingPicker = false; shelf.failure = nil }
            .sheet(isPresented: $creating, onDismiss: {
                if let id = created { created = nil; selection = id; finish(id) }
            }) {
                ShelfEditor(post: items.first, initial: query) { created = $0 }
            }
    }
}

private struct ShelfEditor: View {
    @EnvironmentObject private var shelf: ShelfStore
    @Environment(\.dismiss) private var dismiss
    let editing: ShelfAlbum?
    let post: ForYouItem?
    let commit: (String) -> Void
    @State private var name: String
    @State private var art: ShelfCover?
    @State private var picking = false
    @State private var deleting = false
    init(editing: ShelfAlbum? = nil, post: ForYouItem? = nil, initial: String = "", commit: @escaping (String) -> Void = { _ in }) {
        self.editing = editing
        self.post = post
        self.commit = commit
        _name = State(initialValue: editing?.name ?? initial)
        _art = State(initialValue: editing?.art)
    }
    private var valid: Bool { shelf.valid(name, editing: editing?.id) }
    private var preview: ForYouItem? {
        post ?? editing.flatMap { shelf.state.items(in: $0.id).first }
    }
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(editing == nil ? shelf.label("新建合集", "New collection") : shelf.label("编辑合集", "Edit collection")).font(NuriTheme.font(24, bold: true, serif: true)).foregroundColor(NuriTheme.title)
                Spacer()
                Button(editing == nil ? shelf.label("创建", "Create") : shelf.label("保存", "Save")) {
                    if let id = shelf.putAlbum(name: name, art: art, editing: editing?.id) {
                        commit(id)
                        dismiss()
                    }
                }.disabled(!valid).foregroundColor(valid ? NuriTheme.accent : .secondary).frame(minHeight: 44)
                    .accessibilityIdentifier("commitAlbum")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let p = post {
                        HStack(spacing: 12) {
                            ShelfArt(item: p).frame(width: 64, height: 64)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(p.title).font(NuriTheme.font(16, bold: true))
                                Text(shelf.subtitle(p)).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                            }
                            Spacer()
                        }.padding(12).shelfSurface(22)
                    }
                    Text(shelf.label("合集名称", "Collection name")).font(NuriTheme.font(16, bold: true))
                    HStack {
                        TextField(shelf.label("输入合集名称", "Name your collection"), text: $name).submitLabel(.done).accessibilityIdentifier("albumName")
                        if !name.isEmpty { Button { name = "" } label: { NuriIcon(name: "xmark", size: 16) } }
                    }.padding(.horizontal, 16).frame(height: 54).shelfSurface(18)
                    if !name.isEmpty && !valid {
                        Text(name.count > 24 ? shelf.label("名称最多 24 个字", "Use 24 characters or fewer") : shelf.label("请输入有效且不重复的名称", "Choose a different, nonempty name"))
                            .font(NuriTheme.font(14)).foregroundColor(NuriTheme.accent)
                    }
                    Button { picking = true } label: {
                        HStack(spacing: 14) {
                            if let art { ShelfCoverArt(art: art).frame(width: 68, height: 68) }
                            else if let preview { ShelfArt(item: preview).frame(width: 68, height: 68) }
                            else { NuriIcon(name: "folder").frame(width: 68, height: 68).shelfSurface(14) }
                            Text(shelf.label("合集封面", "Collection cover"))
                            Spacer()
                            Text(shelf.label("更换", "Change")).font(NuriTheme.font(14)).foregroundColor(NuriTheme.accent)
                            NuriIcon(name: "chevron.right", size: 14)
                        }
                    }.buttonStyle(StableButtonStyle())
                    if editing != nil {
                        Button(shelf.label("删除合集", "Delete collection"), role: .destructive) { deleting = true }.frame(maxWidth: .infinity, minHeight: 44)
                    }
                    Button(shelf.label("取消", "Cancel")) { dismiss() }.foregroundColor(NuriTheme.secondary).frame(maxWidth: .infinity, minHeight: 44)
                }.padding(.vertical, 8)
            }.modifier(InteractivePushKeyboard())
        }.padding(.horizontal, 20).padding(.top, 22).font(NuriTheme.font(16)).foregroundColor(NuriTheme.ink)
            .background(Color(red: 1, green: 0.97, blue: 0.97).ignoresSafeArea())
            .tint(NuriTheme.accent).modifier(PushSheetSize(height: 442))
            .sheet(isPresented: $picking) {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                        ForEach(0..<9, id: \.self) { i in
                            Button { art = .preset(i); picking = false } label: {
                                ShelfCoverArt(art: .preset(i)).aspectRatio(1, contentMode: .fit)
                            }.accessibilityLabel(shelf.label("封面 \(i+1)", "Cover \(i+1)"))
                        }
                        ForEach(shelf.state.entries.filter { $0.content.hasArt }) { entry in
                            Button { art = .thumbnail(entry.id); picking = false } label: {
                                ShelfArt(item: entry.content).aspectRatio(1, contentMode: .fit)
                            }.accessibilityLabel(entry.content.title)
                        }
                    }
                    Button(shelf.label("使用默认封面", "Use default cover")) { art = nil; picking = false }.padding()
                }.padding(20).modifier(PushSheetSize(height: 410))
            }
            .alert(shelf.label("删除合集？", "Delete collection?"), isPresented: $deleting) {
                Button(shelf.label("取消", "Cancel"), role: .cancel) {}
                Button(shelf.label("删除合集", "Delete collection"), role: .destructive) {
                    if let id = editing?.id { shelf.delete(id) }
                    dismiss()
                }
            } message: { Text(shelf.label("里面的推文将保留在「未分类」中。", "Your bookmarks will move to Unsorted.")) }
    }
}

private struct ShelfManagement: View {
    @EnvironmentObject private var shelf: ShelfStore
    @Environment(\.dismiss) private var dismiss
    @State private var edit: ShelfAlbum?
    @State private var create = false
    private struct Reordering {
        let id: String
        let translation: CGFloat
    }
    @GestureState private var drag: Reordering?
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 100
    private var albums: [ShelfAlbum] { shelf.state.albums }
    private func destination(_ index: Int, by distance: CGFloat) -> Int {
        min(albums.count - 1, max(0, index + Int((distance / rowHeight).rounded())))
    }
    private func move(_ album: ShelfAlbum, by distance: CGFloat) {
        guard let index = albums.firstIndex(where: { $0.id == album.id }) else { return }
        let target = destination(index, by: distance)
        guard target != index else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            shelf.reorder(IndexSet(integer: index), to: target > index ? target + 1 : target)
        }
    }
    private func offset(_ index: Int) -> CGFloat {
        guard let drag, let source = albums.firstIndex(where: { $0.id == drag.id }) else { return 0 }
        if index == source { return drag.translation }
        let target = destination(source, by: drag.translation)
        if index > source && index <= target { return -rowHeight }
        if index < source && index >= target { return rowHeight }
        return 0
    }
    private func handle(_ album: ShelfAlbum) -> some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 4) {
                    Circle().frame(width: 3, height: 3)
                    Circle().frame(width: 3, height: 3)
                }
            }
        }.foregroundColor(NuriTheme.secondary)
            .frame(width: 44, height: 44).contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($drag) { value, state, _ in
                    state = Reordering(id: album.id, translation: value.translation.height)
                }
                .onEnded { move(album, by: $0.translation.height) })
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("reorder-" + album.id)
            .accessibilityLabel(shelf.label("排序", "Reorder ") + album.name)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(album, by: rowHeight)
                case .decrement: move(album, by: -rowHeight)
                @unknown default: break
                }
            }
    }
    private func row(_ album: ShelfAlbum, at index: Int) -> some View {
        let lifted = drag?.id == album.id
        return HStack(spacing: 0) {
            AlbumMark(album: album).frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text(shelf.title(album)).font(NuriTheme.font(18, bold: true)).foregroundColor(NuriTheme.title).lineLimit(2)
                Text(shelf.count(shelf.state.items(in: album.id).count)).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
            }.padding(.leading, 12)
            Spacer(minLength: 2)
            Button { edit = album } label: { NuriIcon(name: "pencil", size: 18).frame(width: 44, height: 44) }
                .buttonStyle(.borderless).accessibilityLabel(shelf.label("编辑", "Edit") + album.name)
            handle(album)
        }.padding(.leading, 16).padding(.trailing, 8).frame(height: rowHeight)
            .overlay(alignment: .bottom) {
                if index + 1 < albums.count && drag == nil {
                    Rectangle().fill(NuriTheme.accent.opacity(0.12))
                        .frame(height: 1).padding(.leading, 100).padding(.trailing, 22)
                        .allowsHitTesting(false)
                }
            }
            .background(Color.white.opacity(lifted ? 0.96 : 0), in: RoundedRectangle(cornerRadius: 18))
            .offset(y: offset(index)).zIndex(lifted ? 1 : 0)
    }
    var body: some View {
        VStack(spacing: 0) {
            ShelfHeader(title: shelf.label("编辑合集", "Edit collection"), close: true) {
                Button(shelf.label("完成", "Done")) { dismiss() }.padding(.horizontal, 8)
            }
            ScrollView(showsIndicators: false) {
                VStack(spacing: 14) {
                    Button { create = true } label: {
                        Label(shelf.label("新建合集", "New collection"), systemImage: "plus")
                            .font(NuriTheme.font(16, bold: true)).foregroundColor(NuriTheme.accent)
                            .padding(.horizontal, 20).frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                            .shelfSurface(24).contentShape(Rectangle())
                    }.buttonStyle(StableButtonStyle())
                    HStack(spacing: 12) {
                        NuriIcon(name: "bookmark")
                        Text(shelf.label("未分类", "Unsorted"))
                        Spacer()
                        Text(shelf.count(shelf.state.items(in: ShelfAlbum.inbox.id).count)).font(NuriTheme.font(14))
                        NuriIcon(name: "lock", size: 16)
                    }.padding(.horizontal, 20).frame(minHeight: 60).foregroundColor(NuriTheme.secondary).shelfSurface(24)
                    if !albums.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(Array(albums.enumerated()), id: \.element.id) { index, album in
                                row(album, at: index)
                            }
                        }.padding(.vertical, 5).shelfSurface()
                    }
                }.padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 24)
            }
        }.font(NuriTheme.font(16)).shelfScreen()
            .sheet(item: $edit) { ShelfEditor(editing: $0) }
            .sheet(isPresented: $create) { ShelfEditor() }
    }
}

private struct ShelfDetail: View {
    let id: String
    @EnvironmentObject private var shelf: ShelfStore
    @StateObject private var playback = ForYouNarrationPlayback()
    @State private var activeGrant: AlphaVoiceGrant?
    @State private var playingKey: String?
    @State private var repeatMode = ForYouRepeatMode.once
    @State private var loadTask: Task<Void, Never>?
    @State private var resumeAt: Double = 0
    @Environment(\.dismiss) private var dismiss
    @State private var organizing = false
    @State private var selected: Set<String> = []
    @State private var moving = false
    @State private var removing = false
    @State private var ascending = false
    @State private var editor: ShelfAlbum?
    private var items: [ForYouItem] { shelf.state.items(in: id, oldestFirst: ascending) }
    private var tracks: [ForYouItem] { items.filter(\.shelfAudio) }
    private var active: ForYouItem? { tracks.first { $0.reference.playbackKey == playingKey } }
    private var selection: [ForYouItem] { items.filter { selected.contains($0.shelfKey) } }
    var body: some View {
        VStack(spacing: 0) {
            ShelfHeader(title: shelf.album(id).map { shelf.title($0) } ?? shelf.label("合集", "Collections")) {
                if organizing {
                    Button(shelf.label("完成", "Done")) { finish() }.padding(.trailing, 6)
                } else if id != ShelfAlbum.inbox.id {
                    ShelfIcon(icon: "ellipsis", label: shelf.label("编辑合集", "Edit collection")) { editor = shelf.album(id) }
                }
            }
            HStack {
                Text(organizing ? shelf.label("已选 \(selection.count) 篇", "\(selection.count) selected") : shelf.count(items.count))
                    .font(NuriTheme.font(organizing ? 16 : 14))
                    .foregroundColor(organizing ? NuriTheme.ink : NuriTheme.secondary)
                Spacer()
                if organizing {
                    Button(selected.count == items.count ? shelf.label("取消全选", "Deselect all") : shelf.label("全选", "Select all")) {
                        selected = selected.count == items.count ? [] : Set(items.map(\.shelfKey))
                    }.font(NuriTheme.font(16)).frame(minHeight: 44).accessibilityIdentifier("shelf-select-all")
                } else if !items.isEmpty {
                    Button { organizing = true } label: {
                        Label(shelf.label("整理", "Organize"), systemImage: "slider.horizontal.3").font(NuriTheme.font(14))
                            .padding(.horizontal, 12).frame(height: 32).shelfSurface(16)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityIdentifier("organize")
                }
            }.padding(.horizontal, 24).frame(minHeight: organizing ? 52 : 44).foregroundColor(NuriTheme.accent)
            ScrollView {
                VStack(spacing: 0) {
                    if !organizing {
                        if let current = active ?? tracks.first {
                            ShelfPlayer(item: current, playback: playback, repeatMode: $repeatMode,
                                        toggle: { play(current) }, skip: { skip($0) })
                        }
                        HStack {
                            Text(shelf.label("合集内容", "Saved items")).font(NuriTheme.font(20, bold: true)).foregroundColor(NuriTheme.title)
                            Spacer()
                            ShelfSort(ascending: $ascending)
                        }.padding(.horizontal, 12).frame(minHeight: 58)
                    }
                    if items.isEmpty {
                        Text(shelf.label("还没有收藏的推文", "No bookmarks yet")).font(NuriTheme.font(16)).frame(maxWidth: .infinity, minHeight: 160).shelfSurface()
                    } else {
                        LazyVStack(spacing: organizing ? 4 : 6) {
                            ForEach(items) { post in row(post) }
                        }.padding(.horizontal, organizing ? 9 : 12)
                            .padding(.vertical, organizing ? 12 : 0)
                            .background { if organizing { Color.clear.shelfSurface() } }
                    }
                }.padding(.horizontal, 12).padding(.top, organizing ? 14 : 6).padding(.bottom, 12)
            }
            if organizing { actions }
        }.shelfScreen()
            .sheet(item: $editor, onDismiss: { if shelf.album(id) == nil { dismiss() } }) { ShelfEditor(editing: $0) }
            .sheet(isPresented: $moving) { ShelfPicker(items: selection, movingFrom: id, done: finish) }
            .alert(shelf.label("取消收藏这 \(selection.count) 篇推文？", "Remove \(selection.count) bookmarks?"), isPresented: $removing) {
                Button(shelf.label("取消", "Cancel"), role: .cancel) {}
                Button(shelf.label("取消收藏", "Remove bookmark"), role: .destructive) { shelf.remove(selection, done: finish) }
            }
            .onChange(of: items.map(\.shelfKey)) { keys in
                selected.formIntersection(keys)
                if keys.isEmpty { finish() }
            }
            .onChange(of: tracks.map(\.reference.playbackKey)) { keys in
                if let playingKey, !keys.contains(playingKey) { stop(reset: true) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in
                resumeAt = 0
                if activeGrant != nil { stop(reset: true) }
            }
            .onChange(of: playback.duration) { duration in
                guard duration > 0, resumeAt > 0 else { return }
                if resumeAt < duration { playback.seek(resumeAt) }
                resumeAt = 0
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                    playback.interrupt()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
                if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    playback.interrupt()
                }
            }
            .onDisappear { stop(reset: false) }
    }
    private func finish() { selected = []; organizing = false }
    private var actions: some View {
        GeometryReader { bounds in
            let available = max(0, bounds.size.width - 12)
            HStack(spacing: 12) {
                Button { removing = true } label: {
                    Text(shelf.label("取消收藏", "Remove bookmark"))
                        .foregroundColor(NuriTheme.accent)
                        .frame(width: available * 136 / 342, height: 48)
                        .shelfSurface(24).contentShape(Capsule())
                }.accessibilityIdentifier("shelf-remove-selected")
                Button { moving = true } label: {
                    Text(shelf.label("移至合集", "Move to collection"))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48)
                        .background(NuriTheme.accent, in: Capsule()).contentShape(Capsule())
                }.accessibilityIdentifier("shelf-move-selected")
            }.font(NuriTheme.font(16)).lineLimit(2).minimumScaleFactor(0.8)
        }
        .frame(height: 48).padding(.horizontal, 24).padding(.bottom, 26)
        .disabled(selection.isEmpty).opacity(selection.isEmpty ? 0.5 : 1)
    }

    private func row(_ post: ForYouItem) -> some View {
        let active = playingKey == post.reference.playbackKey && post.shelfAudio
        let checked = selected.contains(post.shelfKey)
        return HStack(spacing: 8) {
            if organizing {
                Button {
                    if !selected.insert(post.shelfKey).inserted { selected.remove(post.shelfKey) }
                } label: {
                    HStack(spacing: 12) {
                        SelectionMark(selected: checked)
                        rowTitle(post, size: 64)
                    }.padding(.horizontal, 16).frame(minHeight: 92).contentShape(Rectangle())
                }.buttonStyle(StableButtonStyle())
                    .accessibilityAddTraits(checked ? .isSelected : [])
            } else {
                Button {
                    stop(reset: false)
                    shelf.reader = ShelfReader(item: post, album: id, ascending: ascending)
                } label: {
                    rowTitle(post, size: 52).padding(.leading, 12)
                        .frame(minHeight: 76).contentShape(Rectangle())
                }.buttonStyle(StableButtonStyle())
                if post.shelfAudio {
                    Button { play(post) } label: {
                        NuriIcon(name: active ? (playback.playing ? "waveform" : "pause.fill") : "headphones",
                                 size: 20, tint: active ? NuriTheme.accent : NuriTheme.ink)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.padding(.trailing, 6)
                        .accessibilityLabel((active && playback.playing ? shelf.label("暂停", "Pause ") : shelf.label("听", "Listen to ")) + post.title)
                }
            }
        }
        .background {
            if organizing ? checked : active {
                RoundedRectangle(cornerRadius: 18).fill(Color(red: 0.91, green: 0.84, blue: 0.94).opacity(0.55))
            }
        }
    }
    private func rowTitle(_ post: ForYouItem, size: CGFloat) -> some View {
        HStack(spacing: 12) {
            ShelfArt(item: post, radius: organizing ? 16 : 12).frame(width: size, height: size)
            VStack(alignment: .leading, spacing: 5) {
                Text(post.title.replacingOccurrences(of: "\n", with: ""))
                    .font(NuriTheme.font(organizing ? 16 : 14, bold: !organizing)).lineLimit(2)
                    .foregroundColor(!organizing && playingKey == post.reference.playbackKey ? NuriTheme.accent : NuriTheme.ink)
                Text(organizing ? shelf.caption(post) : shelf.subtitle(post))
                    .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.multilineTextAlignment(.leading).contentShape(Rectangle())
    }

    private func stop(reset: Bool) {
        loadTask?.cancel()
        loadTask = nil
        if !reset && playback.duration > 0 { resumeAt = playback.finished ? 0 : playback.position }
        activeGrant = nil
        playback.stop()
        if reset { playingKey = nil; resumeAt = 0 }
    }

    private func skip(_ step: Int) {
        let queue = tracks
        guard !queue.isEmpty else { return }
        let index = queue.firstIndex { $0.reference.playbackKey == playingKey } ?? 0
        let next = queue[(index + step + queue.count) % queue.count]
        if next.reference.playbackKey == playingKey && playback.duration > 0 { playback.restart() }
        else { start(next, automatic: false) }
    }

    private func play(_ item: ForYouItem) {
        if playingKey == item.reference.playbackKey {
            if playback.duration > 0 { playback.toggle(); return }
            if playback.loading { return }
        }
        start(item, automatic: false)
    }

    private func advance(after item: ForYouItem) {
        // Resolve against the current membership and sort order, including edits
        // made while the just-finished track was playing.
        let queue = shelf.state.tracks(in: id, oldestFirst: ascending)
        guard let index = queue.firstIndex(where: { $0.reference.playbackKey == item.reference.playbackKey }) else {
            stop(reset: true)
            return
        }
        guard playingKey == item.reference.playbackKey,
              let next = repeatMode.nextIndex(after: index, count: queue.count) else { return }
        if next == index { playback.restart() }
        else { start(queue[next], automatic: true) }
    }

    private func start(_ item: ForYouItem, automatic: Bool) {
        guard item.shelfAudio else { return }
        loadTask?.cancel()
        activeGrant = nil
        if playingKey != item.reference.playbackKey { resumeAt = 0 }
        playingKey = item.reference.playbackKey
        let preparation = playback.beginPreparing()
        let title = item.title.replacingOccurrences(of: "\n", with: "")
        loadTask = Task { @MainActor in
            @MainActor func valid() -> Bool {
                !Task.isCancelled && playback.isPreparing(preparation) && playingKey == item.reference.playbackKey &&
                    tracks.contains { $0.reference.playbackKey == item.reference.playbackKey }
            }
            do {
                guard shelf.service.aiAllowed else { throw AlphaVoiceError.declined }
                let service = shelf.service
                let grant = try await AlphaVoiceAccess.shared.authorize(token: service.token)
                guard valid() else { return }
                try grant.validate(token: service.token)
                activeGrant = grant
                guard let article = try await service.detail(item.reference),
                      let script = article.narration(mode: .article, fallbackLocale: shelf.language.code) else {
                    if valid() { playback.fail() }
                    return
                }
                guard valid() else { return }
                let (text, locale, edition) = script
                try grant.validate(token: service.token)
                playback.requireVoiceOnResume(grant, service: service, reference: article.item.reference,
                                              text: text, locale: locale, edition: edition)
                let generated = try await service.narrationFile(text, locale: locale, grant: grant, edition: edition, cached: nil) { part in
                    guard valid(), resumeAt == 0, (try? grant.validate(token: service.token)) != nil else { return }
                    playback.preview(part, title: title, allowBackground: automatic)
                }
                guard valid(), (try? grant.validate(token: service.token)) != nil else {
                    try? FileManager.default.removeItem(at: generated)
                    if valid() { playback.fail() }
                    return
                }
                playback.prepare(text, language: locale == "en" ? "en-US" : locale, voice: grant.voice,
                                 generated: generated, title: title, allowBackground: automatic,
                                 onEnd: { advance(after: item) })
            } catch AlphaAPIError.unauthorized {
                guard valid() else { return }
                stop(reset: true)
                shelf.onUnauthorized()
            } catch { if valid() { playback.fail(error, language: shelf.language) } }
        }
    }
}

private struct ShelfPlayer: View {
    let item: ForYouItem
    @ObservedObject var playback: ForYouNarrationPlayback
    @Binding var repeatMode: ForYouRepeatMode
    let toggle: () -> Void
    let skip: (Int) -> Void
    @EnvironmentObject private var shelf: ShelfStore
    private var waiting: Bool { playback.loading && playback.duration <= 0 }
    private var repeatLabel: String {
        switch repeatMode {
        case .once: return shelf.label("顺序播放一次", "Play once")
        case .playlist: return shelf.label("列表循环", "Repeat collection")
        case .single: return shelf.label("单集循环", "Repeat one")
        }
    }
    private var playLabel: String {
        if playback.failed { return shelf.label("重试", "Retry") }
        if playback.finished { return shelf.label("重新播放", "Replay") }
        return playback.playing ? shelf.label("暂停", "Pause") : shelf.label("播放合集", "Play collection")
    }

    var body: some View {
        VStack(spacing: 5) {
            HStack(alignment: .top, spacing: 16) {
                ShelfArt(item: item, radius: 20).frame(width: 106, height: 106)
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.title).font(NuriTheme.font(20, bold: true)).lineLimit(2)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        .foregroundColor(NuriTheme.title)
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .topLeading)
                    ShelfScrubber(playback: playback)
                        .id(item.shelfKey)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 0) {
                Button(action: playback.changeSpeed) {
                    Text(String(format: "%g×", playback.rate)).font(NuriTheme.font(16)).frame(width: 44, height: 44)
                }.accessibilityLabel(shelf.label("切换倍速", "Playback speed"))
                    .accessibilityValue(String(format: "%g×", playback.rate))
                Spacer(minLength: 0)
                Button { skip(-1) } label: {
                    NuriIcon(name: "backward.end", size: 20, tint: NuriTheme.title).frame(width: 44, height: 44)
                }.accessibilityLabel(shelf.label("上一篇", "Previous"))
                Spacer(minLength: 0)
                Button(action: toggle) {
                    ZStack {
                        Circle().fill(NuriTheme.title)
                        if waiting { ProgressView().tint(.white) }
                        else {
                            Image(systemName: playback.failed ? "arrow.clockwise" : playback.playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 24)).foregroundColor(.white)
                        }
                    }.frame(width: 72, height: 72)
                }.disabled(waiting)
                    .accessibilityLabel(playLabel).accessibilityIdentifier("shelf-play")
                Spacer(minLength: 0)
                Button { skip(1) } label: {
                    NuriIcon(name: "forward.end", size: 20, tint: NuriTheme.title).frame(width: 44, height: 44)
                }.accessibilityLabel(shelf.label("下一篇", "Next"))
                Spacer(minLength: 0)
                Button { repeatMode = repeatMode.cycled(inAlbum: true) } label: {
                    NuriIcon(name: repeatMode.symbol, size: 24, tint: NuriTheme.ink).frame(width: 44, height: 44)
                }.accessibilityLabel(repeatLabel)
                    .accessibilityHint(shelf.label("点按切换", "Tap to change"))
                    .accessibilityIdentifier("shelf-repeat")
            }.buttonStyle(StableButtonStyle())
            if playback.failed {
                Text(playback.failureMessage ?? shelf.label("无法播放，请重试。", "Unable to play. Try again.")).font(NuriTheme.font(14))
            }
        }.padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 9)
            .frame(minHeight: 212).shelfSurface()
    }
}

private struct ShelfScrubber: View {
    @ObservedObject var playback: ForYouNarrationPlayback
    @EnvironmentObject private var shelf: ShelfStore
    @GestureState private var scrubTime: Double?
    private var position: Double { scrubTime ?? playback.position }
    private var duration: Double { playback.duration }
    private var canSeek: Bool { duration.isFinite && duration > 0 }
    private var totalLabel: String { canSeek && !playback.partial ? time(duration) : "–:––" }

    private func time(_ value: Double) -> String {
        guard value.isFinite, value >= 0 else { return "–:––" }
        return String(format: "%02d:%02d", Int(value) / 60, Int(value) % 60)
    }

    private func target(_ x: CGFloat, width: CGFloat) -> Double {
        guard canSeek, width > 0 else { return 0 }
        return min(1, max(0, Double(x / width))) * duration
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let fill = canSeek ? width * CGFloat(min(1, max(0, position / duration))) : 0
            VStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    Capsule().fill(NuriTheme.accent.opacity(0.22)).frame(height: 4)
                    Capsule().fill(NuriTheme.accent).frame(width: fill, height: 4)
                    Circle().fill(NuriTheme.accent).frame(width: 12, height: 12)
                        .offset(x: max(0, min(width - 12, fill - 6)))
                }.frame(height: 24)
                HStack {
                    Text(time(position))
                    Spacer()
                    Text(totalLabel)
                }.font(NuriTheme.font(12)).monospacedDigit().foregroundColor(NuriTheme.secondary)
            }
            .frame(width: width, height: 44, alignment: .top)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($scrubTime) { value, state, _ in
                    state = target(value.location.x, width: width)
                }
                .onEnded { value in
                    guard canSeek else { return }
                    playback.seek(target(value.location.x, width: width))
                })
        }
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shelf.label("合集朗读进度", "Collection playback progress"))
        .accessibilityValue(time(position) + " / " + totalLabel)
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            playback.seek(position + (direction == .increment ? 15 : -15))
        }
        .accessibilityIdentifier("shelf-playback-progress")
        .disabled(!canSeek)
    }
}
#endif

// Device-only editions. Their identifiers are scoped to the local shelf and
// never act as URLs or authorized content IDs on the recommendation service.
private enum P01Reading: String, Codable, CaseIterable, Sendable {
    case conversation, story, pinwheel, firstBite, reread, cartoons

    var cover: String {
        switch self {
        case .conversation: return "ExplainTalk"
        case .story: return "PushP01Cover1"
        case .pinwheel: return "ExplainPinwheel"
        case .firstBite: return "PushP01Topic0"
        case .reread: return "PushP01Topic1"
        case .cartoons: return "PushP01Topic2"
        }
    }

    func title(_ l: ForYouLanguage) -> String {
        switch self {
        case .conversation: return l.copy("Your baby babbles. What can you say back?", "宝宝咿呀学语时，怎么接话？", "寶寶咿呀學語時，怎麼接話？")
        case .story: return l.copy("Just one more bedtime story?", "睡前故事，一定要再讲一遍吗？", "睡前故事，一定要再講一遍嗎？")
        case .pinwheel: return l.copy("Will the pinwheel spin from another angle?", "换个方向吹，小风车还会转吗？", "換個方向吹，小風車還會轉嗎？")
        case .firstBite: return l.copy("How do we prepare a first taste?", "第一口辅食怎么做？", "第一口輔食怎麼做？")
        case .reread: return l.copy("How many times should we read it?", "睡前故事要讲几遍？", "睡前故事要講幾遍？")
        case .cartoons: return l.copy("Tears when the cartoon ends?", "关掉动画片，孩子就哭？", "關掉動畫片，孩子就哭？")
        }
    }
    func heading(_ l: ForYouLanguage) -> String {
        switch self {
        case .conversation: return l.copy("First sounds", "咿呀学语", "咿呀學語")
        case .story: return l.copy("Reading together", "亲子共读", "親子共讀")
        case .pinwheel: return l.copy("Wind experiments", "风向实验", "風向實驗")
        case .firstBite: return l.copy("First foods", "宝宝辅食", "寶寶輔食")
        case .reread: return l.copy("Bedtime", "睡前时光", "睡前時光")
        case .cartoons: return l.copy("Big feelings", "情绪与沟通", "情緒與溝通")
        }
    }
    func preview(_ l: ForYouLanguage) -> ForYouItem {
        let ref = ForYouReference(kind: .personalized, itemID: "p01_" + rawValue,
                                  template: self == .conversation ? "U2" : "U1")
        return ForYouItem(reference: ref, title: title(l), fullLength: self == .conversation,
                          topicTitle: heading(l), topicQuestion: title(l), contentLanguage: l.code,
                          hasNarration: true, p01Reading: self)
    }
    var edition: ReadingLibrary.Edition {
        switch self {
        case .conversation: return ReadingLibrary.conversation
        case .story: return ReadingLibrary.story
        case .pinwheel: return ReadingLibrary.pinwheel
        case .firstBite: return ReadingLibrary.firstBite
        case .reread: return ReadingLibrary.reread
        case .cartoons: return ReadingLibrary.cartoons
        }
    }

    func paragraphs(_ l: ForYouLanguage) -> [String] {
        edition.passages.map { l.localized($0.zh, $0.en) }
    }

    func caption(_ l: ForYouLanguage) -> String {
        let text = paragraphs(l).joined(separator: "\n")
        let minutes = l.code == "en" ? Double(text.split(whereSeparator: \.isWhitespace).count) / 220 : Double(text.count) / 320
        let count = max(1, Int(minutes.rounded()))
        return self == .conversation
            ? l.copy("Deep read · \(count) min", "深度图文 · \(count) 分钟", "深度圖文 · \(count) 分鐘")
            : l.copy("Quick read · \(count) min", "快速短读 · \(count) 分钟", "快速短讀 · \(count) 分鐘")
    }
}

// Audited, offline editions only. These bindings never supply a generic
// fallback for other titles, users, or later versions of an online story.
private enum ReadingLibrary {
    typealias Source = ForYouArticle.Source
    typealias Section = ForYouArticle.Section
    typealias Figure = ForYouArticle.Figure

    struct Passage {
        let title, headingEN, zh, en: String
        let references: [Int]
        let scene: String?
        init(_ title: String, _ headingEN: String, _ zh: String, _ en: String, _ references: [Int], _ scene: String?) {
            self.title = title
            self.headingEN = headingEN
            self.zh = zh
            self.en = en
            self.references = references
            self.scene = scene
        }
    }

    struct Edition {
        let sources: [Source]
        let passages: [Passage]
        func make(_ item: ForYouItem, _ language: ForYouLanguage) -> ForYouArticle {
            let long = item.p01Reading == .conversation
            let short = item.p01Reading != nil && !long
            var article = ForYouArticle(item: item, links: sources)
            article.orderedReading = true
            for (i, p) in passages.enumerated() {
                let role = short ? "step" : (long && i == 0 ? "intro" : (long && i == passages.count - 1 ? "summary" : "section"))
                let block = item.reference.itemID + "-" + String(i)
                let links = p.references.compactMap { sources.indices.contains($0) ? sources[$0] : nil }
                guard !links.isEmpty, links.count == p.references.count else { continue }
                let heading = p.title.isEmpty ? nil : language.localized(p.title, p.headingEN)
                var section = Section(title: heading, body: language.localized(p.zh, p.en),
                                      links: links, blockID: block, sectionID: block, role: role)
                if let scene = p.scene, let photo = illustration(scene, language) {
                    section.figures = [photo]
                }
                article.sections.append(section)
            }
            return article
        }
    }

    // Two legacy texts predate scene-v1. Never assign these photographs on a
    // keyword hit or on a revised, withdrawn, unsigned or unreferenced passage.
    static func illustrateKnownEdition(_ article: inout ForYouArticle, _ language: ForYouLanguage) {
        let rows = article.sections
        guard !rows.isEmpty, rows.allSatisfy({ $0.images.isEmpty && $0.figures.isEmpty }) else { return }
        let steps = rows.indices.filter { rows[$0].role == "step" }
        let texts = ["通路尽量保持畅通，减少宝宝走路时碰撞", "尖角家具加护角，边缘贴防护条",
                     "插座加保护盖，柜门抽屉装安全锁", "窗户加固并上锁，窗前别放可攀爬物",
                     "楼梯口、阳台等高处要加防护，防跌落"]
        if article.item.reference.kind == .dailyPost,
           steps.map({ P01Topic.key(rows[$0].body) }) == texts.map(P01Topic.key),
           steps.allSatisfy({ !rows[$0].links.isEmpty }) {
            let images = [["Path"], ["Corner"], ["Outlet", "Cabinet"], ["Window"], ["Gate"]]
            for (index, names) in zip(steps, images) {
                article.sections[index].figures = names.compactMap { illustration("Explain" + $0, language) }
            }
            if article.item.image == nil { article.item.exactIllustration = "ExplainPath" }
            return
        }
        let text = "语言发展不只包括会说多少词，也包括是否会看向交流对象、使用手势、理解简单指令和轮流互动。你可以记录孩子自然表达的方式，并在日常活动中跟随他的注意点，用短句描述正在发生的事，留出回应时间。\n\n里程碑是帮助家长及时行动的观察工具，不是给孩子贴标签。如果孩子出现已掌握能力倒退、对声音反应很少，或你持续担心，请和儿科医生讨论听力与发展筛查。"
        let paragraphs = text.components(separatedBy: "\n\n")
        guard article.item.reference.kind == .personalized, article.item.reference.itemID == "learn_language_milestones",
              rows.map(\.body).joined(separator: "\n\n").hasPrefix(text) else { return }
        let combined = rows.first?.body == text
        guard combined || rows.prefix(2).map(\.body) == paragraphs else { return }
        let art = ["ExplainPoint", "ExplainEcho"].compactMap { illustration($0, language) }
        guard art.count == 2 else { return }
        // Both actions illustrate communication. Neither is a medical test.
        article.sections[0].figures = art
        let references = learn_language_milestones.sources
        for i in (combined ? 0..<1 : 0..<2) where article.sections[i].links.isEmpty {
            article.sections[i].links = references
        }
        for source in references where !article.links.contains(where: { $0.url == source.url }) {
            article.links.append(source)
        }
        if article.item.image == nil { article.item.exactIllustration = "ExplainTalk" }
    }

    static func illustration(_ name: String, _ language: ForYouLanguage) -> Figure? {
        let line: String
        switch name {
        case "ExplainRabbit": line = language.localized("两个人的目光都落在孩子指的小兔上。", "Both look at the rabbit the child points to.")
        case "ExplainEcho": line = language.localized("面对面，学宝宝刚才发出的声音。", "Face each other and echo the sound.")
        case "ExplainReach": line = language.localized("宝宝伸手去够红球，正好可以说出球的名字。", "Name the red ball as your baby reaches for it.")
        case "ExplainWait": line = language.localized("递出积木，停一停，等宝宝伸手来接。", "Offer the block and wait for your baby to reach.")
        case "ExplainRead": line = language.localized("让孩子翻到想一起看的那一页。", "Let your child turn to a favorite page.")
        case "ExplainMoon": line = language.localized("顺着孩子的手指，一起看看画里的月亮。", "Follow your child’s finger to the moon in the picture.")
        case "ExplainBlow": line = language.localized("从正面吹，留意叶片开始转动的时刻。", "Watch the blades as you blow from the front.")
        case "ExplainSide": line = language.localized("侧转风车，观察叶片的转动方向。", "Turn it sideways and observe the direction of spin.")
        case "ExplainPark": line = language.localized("举起风车，让叶片迎着风。", "Hold the wheel facing the breeze.")
        case "ExplainSpoon": line = language.localized("用小勺取少量打细的食物。", "A small spoonful of smooth purée.")
        case "ExplainTimer": line = language.localized("计时结束，一起把屏幕收起来。", "Put the screen away when time is up.")
        case "ExplainChoice": line = language.localized("把两本书放在孩子够得到的地方，由孩子来选。", "Offer a choice of two books within reach.")
        case "ExplainOptions": line = language.localized("把两件可以玩的玩具放在孩子面前，让他挑。", "Offer two toys your child can choose between.")
        case "ExplainArms": line = language.localized("举起双臂也是在用动作表达。", "Raised arms are one way a baby communicates.")
        case "ExplainPlate": line = language.localized("熟悉的食物旁边，放一小份新食物。", "Serve a small taste alongside a familiar food.")
        case "ExplainRoll": line = language.localized("来回传球，观察宝宝怎样伸手接。", "Pass the ball back and forth and notice the reach.")
        case "ExplainTalk": line = language.localized("两人面对面，留意宝宝的目光和发声。", "Watch your baby’s gaze and listen to their sounds.")
        case "ExplainPoint": line = language.localized("顺着宝宝的目光，指一指窗外的小狗。", "Follow your baby’s gaze and point to the dog.")
        case "ExplainWindow": line = language.localized("窗前留空，移开可攀爬的家具。", "Keep climbable furniture away from the window.")
        case "ExplainPath": line = language.localized("玩具收到一旁，地面留出连续的通道。", "Move toys to one side to keep a clear path.")
        case "ExplainCorner": line = language.localized("防撞角包住桌角的尖端和两侧。", "The bumper wraps around both edges of the corner.")
        case "ExplainCabinet": line = language.localized("柜门合拢后，锁扣连接两个把手。", "The child latch spans both handles of the closed cabinet.")
        case "ExplainGate": line = language.localized("楼梯口的安全门处于关闭状态。", "The gate at the foot of the stairs is closed.")
        case "ExplainOutlet": line = language.localized("插座的防护盖处于合拢状态。", "The protective outlet cover is closed.")

        default: return nil
        }
        guard let url = URL(string: "nuri-illustration://" + name) else { return nil }
        let label = language.copy("AI illustration", "AI 示意图", "AI 示意圖")
        var fig = Figure(id: name, url: url, alt: line, caption: line + " · " + label, crop: nil, cover: false)
        fig.bundledPhoto = name
        return fig
    }
    static let learn_picky_eating = Edition(sources: [
        Source(title: "Picky Eating in Toddlers: 10 Tips for Parents", url: URL(string: "https://www.healthychildren.org/English/ages-stages/toddler/nutrition/Pages/picky-eaters.aspx")!, publisher: "American Academy of Pediatrics"),
    ], passages: [
        Passage("", "", "一家人一起吃饭时，可以在桌上放一种孩子已经喜欢的食物，再配一点新食物。也可以从孩子愿意吃的那一样出发，挑颜色、口味或口感相近的食物，给他一次尝试的机会。", "At a family meal, include a food your toddler already enjoys and offer a small portion of something new alongside it. One way to choose the new food is to look for a color, flavor or texture similar to something your child likes.", [0], "ExplainPlate"),
        Passage("", "", "孩子这次没吃，可以改天再端上桌。大人负责准备和提供食物，吃不吃由孩子决定。让餐桌上少一点催促，也尽量别拿点心换孩子多吃一口。", "If your child passes on it, offer it another day. You choose what to serve and your toddler decides whether to eat. Avoid pressuring your child to eat or promising a treat in exchange for another bite.", [0], nil),
    ])

    static let learn_sleep_routine = Edition(sources: [
        Source(title: "Brush, Book, Bed: How to Structure Your Child’s Nighttime Routine", url: URL(string: "https://www.healthychildren.org/English/healthy-living/oral-health/Pages/Brush-Book-Bed.aspx")!, publisher: "American Academy of Pediatrics"),
        Source(title: "Reading Tips for Parents of Toddlers", url: URL(string: "https://www.readingrockets.org/topics/activities/articles/reading-tips-parents-toddlers")!, publisher: "Reading Rockets"),
    ], passages: [
        Passage("", "", "美国儿科学会给出了一套简单的睡前安排。先帮孩子刷牙，再一起读一两本喜欢的书，最后在每天差不多的时间上床。每天照着相近的顺序做，孩子就更容易知道下一步要做什么。", "The American Academy of Pediatrics suggests a simple bedtime routine. Help your child brush their teeth, share a favorite book or two, then go to bed at a consistent time each night. A familiar order lets your child know what to expect next.", [0], "ExplainChoice"),
        Passage("", "", "如果孩子只能专心听一小会儿，就选文字简短的绘本。读到熟悉的地方，可以停一停，让孩子接下去。孩子没兴致时，剩下的故事也可以换个时间再读。", "For a toddler who listens only briefly, choose a book with short, simple text. Pause at a familiar phrase so your child can join in. If they lose interest, save the rest for another time.", [1], nil),
    ])

    static let learn_big_feelings = Edition(sources: [
        Source(title: "Screen Time & Temper Tantrums: Helpful Tips for Parents", url: URL(string: "https://www.healthychildren.org/English/family-life/Media/Pages/screen-time-and-temper-tantrums-helpful-tips-for-parents.aspx")!, publisher: "American Academy of Pediatrics"),
    ], passages: [
        Passage("", "", "开始看动画片前，先和孩子说好能看多久。可以用设备自带的限时提醒。如果提前提醒对孩子有帮助，也可以让他自己设置计时器。", "Before a cartoon starts, agree on how long your child can watch. Try the device’s built-in time reminders. If a warning helps your child, let them set the timer themselves.", [0], "ExplainTimer"),
        Passage("", "", "到点关掉屏幕，孩子哭了，大人先停一停，深呼吸几次。简短地表示理解，再提醒孩子已经到收起设备的时间。先把长篇的道理放一放，给孩子一个熟悉、安全的角落慢慢平静下来。", "If your child cries when the screen goes off, pause and take a few deep breaths. Briefly acknowledge how hard it is to stop and remind them it’s time to put the device away. Save the longer discussion for later and offer a familiar, safe place to settle.", [0], nil),
    ])

    static let learn_serve_and_return = Edition(sources: [
        Source(title: "5 Steps for Brain-Building Serve and Return", url: URL(string: "https://developingchild.harvard.edu/wp-content/uploads/2024/10/HCDC_ServeReturn_for_Parents_Caregivers_2019.pdf")!, publisher: "Center on the Developing Child at Harvard University"),
        Source(title: "Milestones by 15 Months", url: URL(string: "https://www.cdc.gov/act-early/milestones/15-months.html")!, publisher: "Centers for Disease Control and Prevention"),
    ], passages: [
        Passage("", "", "孩子伸手指向一样东西时，先顺着手指看过去。可以点点头，或者把他指的玩具拿近些，一起看看。这样，孩子就能看出你也注意到了他感兴趣的东西。", "When your child points, look in that direction. Nod or bring the toy closer so you can look at it together. This lets your child know you noticed what caught their attention.", [0], "ExplainRabbit"),
        Passage("", "", "美国疾控中心给十五个月孩子家庭的建议是，先说出孩子所指物品的名字，等几秒，听听孩子会不会出声。如果他出了声，回应他，再把物品的名字说一遍。", "The CDC suggests that families with a 15-month-old name the object their child points to and wait a few seconds for a sound. If the child makes one, acknowledge it and say the object’s name again.", [1], nil),
    ])

    static let learn_tantrum_boundaries = Edition(sources: [
        Source(title: "Top Tips for Surviving Tantrums", url: URL(string: "https://www.healthychildren.org/English/family-life/family-dynamics/communication-discipline/Pages/Temper-Tantrums.aspx")!, publisher: "American Academy of Pediatrics"),
    ], passages: [
        Passage("", "", "孩子发脾气时，先看眼前有没有危险。如果孩子正在打人或咬人，立即制止，必要时带孩子离开当时的环境，让他知道这些行为不能继续。", "During a tantrum, check for immediate danger. If your child hits or bites, intervene right away. Move your child out of the situation if needed and make it clear that the behavior has to stop.", [0], nil),
        Passage("", "", "在一些小事上，给孩子几个你都能接受的选项，让他自己选。也可以换个房间，或者拿一件更安全的玩具转移注意力。想守住的规则，尽量每天都用一致的方式执行。", "For smaller decisions, offer a few choices that work for you and let your child choose. Try changing rooms or offering a safer toy to redirect attention. Aim to handle the limits you set consistently from day to day.", [0], "ExplainOptions"),
    ])

    static let learn_language_milestones = Edition(sources: [
        Source(title: "Your Baby's Hearing and Communicative Development Checklist", url: URL(string: "https://www.nidcd.nih.gov/health/your-babys-hearing-and-communicative-development-checklist")!, publisher: "National Institute on Deafness and Other Communication Disorders"),
        Source(title: "Milestones by 9 Months", url: URL(string: "https://www.cdc.gov/act-early/milestones/9-months.html")!, publisher: "Centers for Disease Control and Prevention"),
    ], passages: [
        Passage("", "", "观察七个月到一岁的宝宝，可以留意他听到声音时会不会转头去看，和人交流时有没有挥手、举起胳膊，咿呀发声时会不会把不同的音连起来。这些都是日常交流中看得到、听得到的细节。", "Between seven months and a year, notice whether your baby turns toward sounds, waves or lifts their arms to communicate, and strings sounds together while babbling. These are details you can see and hear in everyday interactions.", [0], "ExplainArms"),
        Passage("", "", "美国疾控中心给九个月宝宝家庭举了两个例子。听见宝宝咿呀发声，可以学一声，再接一个带有这个音的简单词。翻书时，可以指着宝宝正在看的图，说出图里画的东西。", "The CDC offers two ideas for families with a nine-month-old. Repeat a sound your baby makes and add a simple word that uses that sound. When sharing a book, point to the picture your baby is looking at and name what’s in it.", [1], "ExplainEcho"),
    ])

    static let learn_home_safety = Edition(sources: [
        Source(title: "Safety for Your Child: 1 to 2 Years", url: URL(string: "https://www.healthychildren.org/English/ages-stages/toddler/Pages/Safety-for-Your-Child-1-to-2-Years.aspx")!, publisher: "American Academy of Pediatrics"),
        Source(title: "Childproofing Your Home - Several Safety Devices to Help Protect Your Children from Home Hazards", url: URL(string: "https://www.cpsc.gov/safety-education/safety-guides/kids-and-babies/Childproofing-Your-Home")!, publisher: "U.S. Consumer Product Safety Commission"),
    ], passages: [
        Passage("", "", "孩子开始攀爬后，看看窗边、餐桌和厨房台面旁有没有可以踩上去的椅子。把这些椅子移开，留意孩子活动和睡觉的房间里有没有尖角家具。药品和家用化学品要放在孩子看不见也够不到的地方。", "Once your child starts climbing, look for chairs next to windows, tables and kitchen counters. Move them away and check for sharp-edged furniture in rooms where your child plays or sleeps. Keep medicines and household chemicals out of sight and reach.", [0], "ExplainWindow"),
        Passage("", "", "窗户装了纱窗，仍要考虑防坠。美国消费品安全委员会提醒，纱窗挡不住孩子坠落。使用窗户防护装置时，要定期检查固定情况，并确保每个房间至少留有一扇在火灾时能方便逃生的窗。", "Window screens cannot prevent a child from falling. The U.S. Consumer Product Safety Commission recommends checking window guards regularly to make sure they’re secure and keeping at least one window in each room easy to use for escape in a fire.", [1], nil),
    ])

    static let learn_development_milestones = Edition(sources: [
        Source(title: "Milestones by 9 Months", url: URL(string: "https://www.cdc.gov/act-early/milestones/9-months.html")!, publisher: "Centers for Disease Control and Prevention"),
    ], passages: [
        Passage("", "", "以九个月左右的宝宝为例，玩躲猫猫时可以看看他有没有笑，玩具掉到看不见的地方时，留意他会不会寻找。拿着玩具时，还可以观察他怎么把玩具从一只手换到另一只手。", "For a baby around nine months old, notice whether they smile during peekaboo or look for a toy that drops out of sight. When they’re holding a toy, watch how they move it from one hand to the other.", [0], nil),
        Passage("", "", "把观察放进平常的游戏里。可以和宝宝来回传玩具，也可以一起把积木从盒子里倒出来，再放回去。里程碑清单列出了多数宝宝到这个月龄能做的事，正式的发展筛查还需要专门的工具。", "Observe as you play together. Pass a toy back and forth, or tip blocks out of a container and help your baby put them back in. Milestone lists describe what most babies can do by this age. Formal developmental screening requires dedicated tools.", [0], "ExplainRoll"),
    ])

    static let conversation = Edition(sources: [
        Source(title: "5 Steps for Brain-Building Serve and Return", url: URL(string: "https://developingchild.harvard.edu/wp-content/uploads/2024/10/HCDC_ServeReturn_for_Parents_Caregivers_2019.pdf")!, publisher: "Center on the Developing Child at Harvard University"),
        Source(title: "Milestones by 9 Months", url: URL(string: "https://www.cdc.gov/act-early/milestones/9-months.html")!, publisher: "Centers for Disease Control and Prevention"),
        Source(title: "Your Baby's Hearing and Communicative Development Checklist", url: URL(string: "https://www.nidcd.nih.gov/health/your-babys-hearing-and-communicative-development-checklist")!, publisher: "National Institute on Deafness and Other Communication Disorders"),
    ], passages: [
        Passage("", "", "宝宝咿咿呀呀说了一串，你没听出一个词，怎么接？先看看宝宝在看哪里。一个眼神、一声轻喊、举起的两只小手，都可能是这次交流的开头。你可以顺着宝宝的目光看过去，学一学听到的声音，再停下来，把下一回合留给宝宝。", "Your baby has just babbled a whole string of sounds. How do you answer when you can’t make out a word? Start by noticing where your baby is looking. A glance, a little call or two raised arms can open an exchange. Follow that gaze, try the sound you heard and pause for your baby’s turn.", [0, 1, 2], nil),
        Passage("顺着宝宝指的方向看", "Follow where your baby points", "和宝宝在一起时，留意一下他把目光停在了哪里。宝宝可能伸手去够一样东西，也可能只是转过脸，动动手脚，发出一点声音。沿着宝宝看的方向找一找，看看是什么吸引了他。给宝宝穿衣服、在商店排队，都是可以一起观察的时刻。\n\n哈佛大学儿童发展中心把这样的信号比作发球。接球有很多种方式。宝宝指向一件玩具时，你可以把它拿近一些，一起看。宝宝看看玩具，又转过来看你，你也可以点点头、笑一笑，回应刚才的目光。", "When you’re with your baby, notice where their gaze settles. They might reach for something, turn their head, move their limbs or make a sound. Look in the same direction to see what caught their attention. You can share these moments while getting dressed or waiting in line at the store.\n\nHarvard’s Center on the Developing Child compares these signals to a serve in a game. There are many ways to return it. If your baby points to a toy, bring it closer for a shared look. If their gaze moves from the toy to you, a nod or a smile can answer that look.", [0], "ExplainRabbit"),
        Passage("先学一声，再接一个词", "Echo a sound and add a word", "宝宝的声音有时短短一声，有时几个音节连在一起。美国国立卫生研究院下属的 NIDCD 在沟通发展清单中提到，七个月到一岁期间，宝宝可能用长短不同的声音吸引大人的注意，也会试着模仿听见的声音。\n\n大人也可以先模仿宝宝。美国疾控中心在给九个月宝宝家庭的活动建议里，建议先把宝宝刚发的音重复一遍，再选一个带有这个音的简单词说给他听。说完，给宝宝一点时间，听听这回他会怎么回应。", "Sometimes a baby makes one short sound. Other times several syllables come together. The US National Institute on Deafness and Other Communication Disorders, part of the National Institutes of Health, notes that between seven months and a year, babies may use babble of different lengths to get attention and try imitating sounds they hear.\n\nYou can be the one to imitate first. In its activities for families with nine-month-olds, the US Centers for Disease Control and Prevention suggests repeating a sound your baby makes, then saying a simple word that uses that sound. Pause and listen for what comes next.", [2, 1, 0], "ExplainEcho"),
        Passage("说出你们正一起看的东西", "Name what you’re looking at together", "如果宝宝正盯着一只球，接下来可以说什么？先说出球的名字，再看看它的颜色和形状。美国疾控中心举的例子是一只红色的圆球。你们此刻都看着它，眼前就有了和这些词相对应的东西。\n\n翻绘本时也可以这样做。看看宝宝对哪幅图感兴趣，指着图，说出画的是什么。除了眼前的物品，你还可以说说宝宝正在做的动作，或者用表情和语气，把你观察到的感受表达出来。", "If your baby is looking at a ball, what could you say next? Start with its name, then notice its color and shape. The CDC uses the example of a round red ball. With both of you looking at it, the words have something concrete to refer to.\n\nTry this with a picture book, too. Notice which picture catches your baby’s interest, point to it and name what you see. You can also put an action into words or use your face and voice to reflect how you think your baby is feeling.", [1, 0], "ExplainReach"),
        Passage("等一等，也让宝宝决定何时结束", "Wait and notice when your baby is done", "想体会轮流的节奏，可以和宝宝来回传一件玩具。你把玩具递过去，接下来就轮到宝宝了。说话也可以留出这样的间隙。你接完一句，停一停，看看宝宝的脸和手，听听有没有新的声音。有时一来一回就结束了，有时还能接上好几轮。\n\n宝宝松开手里的玩具、拿起另一件，或者扭头去看别处，也可能在告诉你，这一轮已经结束。跟着宝宝停下来，再看看他把注意力转到了哪里。", "To feel the rhythm of taking turns, pass a toy back and forth. Once you hand it over, it’s your baby’s turn. Leave the same space in a conversation. After you respond, pause, watch your baby’s face and hands, and listen for another sound. The exchange might last just one turn each or go on for several rounds.\n\nLetting go of a toy, picking up another one or looking away can mean this turn is over. Pause along with your baby and see what catches their attention next.", [0, 1], "ExplainWait"),
        Passage("小结", "In brief", "下一次听见宝宝咿呀出声，试着从他正在关注的事开始。可以学他的声音，也可以指着眼前的东西说出名字。回应之后留一点安静的时间。宝宝接下来的声音、手势，或是转开的目光，都能帮你决定是接着聊，还是换个话题。", "Next time you hear your baby babble, start with what has their attention. Echo the sound or point to what’s in front of you and name it. Leave a quiet moment after you respond. A sound, a pointing finger or a glance away can guide you toward another turn or a change of subject.", [1, 2, 0], nil),
    ])

    static let story = Edition(sources: [
        Source(title: "Reading with Your Child", url: URL(string: "https://www.readingrockets.org/topics/early-literacy-development/articles/reading-your-child")!, publisher: "Reading Rockets"),
        Source(title: "Reading Tips for Parents of Toddlers", url: URL(string: "https://www.readingrockets.org/topics/activities/articles/reading-tips-parents-toddlers")!, publisher: "Reading Rockets"),
    ], passages: [
        Passage("先让孩子选", "Let your child choose", "睡前又拿来昨天那本书，可以再读。孩子常会选熟悉的故事。把它和其他几本书都放在伸手够得着的地方，让孩子自己挑今晚想听哪一本。", "It is fine to return to a favorite story. Keep it within reach alongside a few other books and let your child choose which one to share tonight.", [0, 1], "ExplainChoice"),
        Passage("把熟悉的一句留给孩子", "Leave a line open", "再读时，等到孩子喜欢的那一句，停在最后几个字前面。孩子可以接着念，或者和你一起说出书里反复出现的那段话。", "On another reading, pause just before the end of a familiar phrase. Your toddler might finish it or join in when a refrain comes around.", [1], "ExplainRead"),
        Passage("跟着孩子翻页", "Follow their interest", "如果孩子想停在某一页，就一起看看那幅图。也有些时候，孩子只想听故事，不想回答问题。听到一半坐不住了，剩下的留到下次再读也可以。", "Stay with a picture your child wants to explore. Sometimes children just want to listen without answering questions. If attention wanders, save the rest for another time.", [0, 1], "ExplainMoon"),
    ])

    static let pinwheel = Edition(sources: [
        Source(title: "Pinwheel Power in the Wind", url: URL(string: "https://earlysciencematters.org/lessons/pinwheel-power-in-the-wind/")!, publisher: "Early Science Matters"),
    ], passages: [
        Passage("试试正面和背面", "Start at the front", "准备一只现成的小风车。先对着它吹一口气，看看叶片能不能转。再从正面和背面分别吹一次，每次都看清楚叶片是静止的，还是开始转动了。", "Take a ready-made pinwheel and blow on it to check that it spins. Try blowing from the front and then the back. Look for movement each time.", [0], "ExplainBlow"),
        Passage("试试侧面和叶片边缘", "Change the angle", "把风车转到侧面，试着从左边和右边吹。再把气吹向叶片的上方和下方。每换一个位置，看看它有没有转。如果转了，这次往哪边转？", "Try the left and right sides, then blow above and below the blades. Each time, watch for movement and see which way the wheel turns.", [0], "ExplainSide"),
        Passage("让自然风来吹", "Test it outdoors", "有风的时候，带着小风车到户外。站在同一个地方，让风车先迎着风，再侧对着风，最后背对着风。和孩子一起比一比，哪次叶片转起来了？", "On a breezy day, try the pinwheel outdoors. Face it into the breeze, turn it sideways and then away. Compare when the blades spin.", [0], "ExplainPark"),
    ])

    static let firstBite = Edition(sources: [
        Source(title: "When, What, and How to Introduce Solid Foods", url: URL(string: "https://www.cdc.gov/infant-toddler-nutrition/foods-and-drinks/when-what-and-how-to-introduce-solid-foods.html")!, publisher: "Centers for Disease Control and Prevention"),
    ], passages: [
        Passage("先看看准备信号", "Look for readiness", "美国疾控中心建议在宝宝大约六个月时，留意能否控制头颈、在支撑下坐稳，以及食物送到嘴边时会不会张嘴。还可以看看宝宝能否把食物从舌尖移到舌头后方并吞咽下去。", "Around six months, look for signs such as steady head and neck control, sitting with support and opening the mouth when food is offered.", [0], nil),
        Passage("从一种食物开始", "Start with one ingredient", "刚开始可以一次只试一种单一成分的食物，方便留意宝宝吃完后的反应。食物的软硬和大小要适合宝宝当前的进食能力。", "Introduce a single ingredient at a time so you can notice reactions. Match texture and size to the feeding skills your baby has now.", [0], nil),
        Passage("看清质地", "Check the texture", "把较硬的蔬菜煮软，再压碎或打成细腻的泥。先少量尝试。宝宝进食时要有大人在旁照看。", "Soften firm vegetables by cooking them and mash or purée them. Offer small amounts and stay with your baby throughout the meal.", [0], "ExplainSpoon"),
    ])

    static let reread = Edition(sources: [
        Source(title: "Reading Tips for Parents of Toddlers", url: URL(string: "https://www.readingrockets.org/topics/activities/articles/reading-tips-parents-toddlers")!, publisher: "Reading Rockets"),
        Source(title: "Brush, Book, Bed: How to Structure Your Child’s Nighttime Routine", url: URL(string: "https://www.healthychildren.org/English/healthy-living/oral-health/Pages/Brush-Book-Bed.aspx")!, publisher: "American Academy of Pediatrics"),
    ], passages: [
        Passage("先看看孩子的兴趣", "Watch for interest", "孩子可能连续几天都要读同一个故事。重复读喜欢的书没有关系，孩子专心的时间短，就从几页读起，留意他什么时候想继续。", "A child may ask for the same story on several nights. Rereading a favorite is fine. A few pages at a time can be enough for a short attention span.", [0], "ExplainRead"),
        Passage("试试一起说", "Share a phrase", "挑一本有重复句子的绘本。念到熟悉的部分，把声音停一下，留出时间让孩子接上那句话。如果孩子只想看图，也可以聊聊图里的东西。", "In a book with repeating lines, pause to let your child join in. If pictures hold their attention, talk about what you see together.", [0], "ExplainMoon"),
        Passage("把读书放进睡前顺序", "Keep a bedtime routine", "可以把刷牙、一起看书、上床这几件事按每天相似的顺序安排。共读的长短看孩子当下的兴趣，没读完的部分可以留到下次。", "Keep a familiar order at night, moving from brushing teeth to books to bed. Follow your child’s interest and come back to unfinished pages later.", [0, 1], nil),
    ])

    static let cartoons = Edition(sources: [
        Source(title: "Screen Time & Temper Tantrums: Helpful Tips for Parents", url: URL(string: "https://www.healthychildren.org/English/family-life/Media/Pages/screen-time-and-temper-tantrums-helpful-tips-for-parents.aspx")!, publisher: "American Academy of Pediatrics"),
    ], passages: [
        Passage("提前约定", "Agree before starting", "在打开屏幕前先和孩子谈好这次能看多久。如果提前提醒能帮到孩子，可以用设备的计时功能，让孩子一起参与设置倒计时。", "Agree on screen time before starting. If advance notice helps, invite your child to help set a timer.", [0], "ExplainTimer"),
        Passage("到点时少说几句", "Keep it short", "屏幕关了，孩子很难过，大人可以先停一下，慢慢呼吸。用简短的话让孩子知道你理解他的失望，再提醒他现在该收起设备了。", "When the screen goes dark and your child gets upset, pause and breathe. Acknowledge the disappointment briefly and restate that it is time to put the device away.", [0], nil),
        Passage("留出平静的空间", "Allow time to settle", "情绪最激动的时候，先不急着讲一大段道理。让孩子到熟悉、安全的地方缓一缓。等情绪平稳后，再一起想想下次关屏时可以怎么做。", "Wait until your child has settled in a familiar, safe place before talking at length. Later, talk together about what might help when screen time ends next time.", [0], nil),
    ])

}

private extension ForYouLanguage {
    func localized(_ simplified: String, _ english: String) -> String {
        if code == "en" { return english }
        if code != "zh-TW" { return simplified }
        return simplified.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? simplified
    }
}


// One disclosure owns every paragraph with this section ID. Untitled
// paragraphs from older payloads keep their original order and visibility.
private func chapters(_ article: ForYouArticle) -> [[ForYouArticle.Section]] {
    var groups: [[ForYouArticle.Section]] = []
    for section in article.sections where section.role != "summary" && section.role != "intro" {
        if let key = section.sectionID, groups.last?.first?.sectionID == key {
            groups[groups.count - 1].append(section)
        } else { groups.append([section]) }
    }
    return groups
}

// Local and delivered editions share the same chapter, credit, gallery and source controls.
private struct SourcedReadingBody<Poster: View>: View {
    let article: ForYouArticle
    let language: ForYouLanguage
    let short: Bool
    @Binding var selectedFigure: ForYouArticle.Figure?
    let showSources: ([ForYouArticle.Source], Bool) -> Void
    let openArticleLink: (URL) -> Void
    let poster: (URL) -> Poster
    @State private var collapsed = Set<Int>()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if short { tips(article) } else { longArticle(article) }
    }

    @ViewBuilder private func sourceIntro(_ article: ForYouArticle) -> some View {
        let count = article.links.count
        if count > 0 {
            Button { showSources(article.links, false) } label: {
                HStack(spacing: 8) {
                    Text(language.copy("Compiled by Nuri · \(count) sources", "Nuri 整理 · 参考 \(count) 篇内容", "Nuri 整理 · 參考 \(count) 篇內容"))
                    NuriIcon(name: "chevron.right", size: 16)
                }.font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 32)
            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier("push.read.allSources")
        } else {
            guideLabel
        }
    }

    private var guideLabel: some View {
        Text(language.copy("Nuri guide", "Nuri 导读", "Nuri 導讀"))
            .font(NuriTheme.font(12)).foregroundColor(NuriTheme.secondary).frame(minHeight: 32)
    }

    private func paragraph(_ text: String) -> some View {
        Text(text).font(NuriTheme.font()).lineSpacing(NuriMetrics.readerBodySpacing).fixedSize(horizontal: false, vertical: true)
    }

    private func readingText(_ block: ForYouArticle.Section) -> some View {
        let lines = block.body.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, text in
                let quote = text.hasPrefix("> ") || text.hasPrefix("“")
                let heading = text.hasPrefix("## ") || text.hasPrefix("### ") ||
                    (text.hasPrefix("**") && text.hasSuffix("**") && text.count > 4)
                let plain = text.hasPrefix("> ") ? String(text.dropFirst(2)) : text
                let cited = i == lines.count - 1 && !block.links.isEmpty
                if cited, let first = block.links.first {
                    let count = block.links.count
                    ReadingParagraph(text: plain, source: first, count: count,
                                     marker: "push.read.cite." + (block.blockID ?? "legacy"),
                                     label: language.copy("View \(count) sources", "查看本段 \(count) 篇来源", "查看本段 \(count) 篇來源"),
                                     onOpen: { showSources(block.links, true) })
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else if quote {
                    HStack(alignment: .top, spacing: 12) {
                        Rectangle().fill(NuriTheme.accent.opacity(0.46)).frame(width: 3)
                        Text(plain).font(NuriTheme.font(19, bold: true, serif: true)).lineSpacing(6)
                            .foregroundColor(NuriTheme.accent)
                    }.fixedSize(horizontal: false, vertical: true)
                } else if heading {
                    let label = text.hasPrefix("**") ? String(text.dropFirst(2).dropLast(2)) : String(text.dropFirst(text.hasPrefix("### ") ? 4 : 3))
                    Text(label).font(NuriTheme.font(18, bold: true)).fixedSize(horizontal: false, vertical: true)
                } else { paragraph(text) }
            }
            if let note = block.citationCaption { Text(note).font(NuriTheme.font(13)).foregroundColor(NuriTheme.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func readingImages(_ figures: [ForYouArticle.Figure]) -> some View {
        ForEach(figures) { figure in
            VStack(alignment: .leading, spacing: 6) {
                Button { selectedFigure = figure } label: {
                    ReadingFigureView(figure: figure, fit: false)
                        .aspectRatio(figure.inlineAspectRatio, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "arrow.up.right.and.arrow.down.left").font(.system(size: 13))
                                .frame(width: 30, height: 30).background(.white.opacity(0.85), in: Circle())
                                .padding(10).accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(StableButtonStyle()).accessibilityLabel(figure.alt)
                .accessibilityHint(language.copy("Enlarge image", "放大图片", "放大圖片"))
                .accessibilityIdentifier("push.read.art." + figure.id)
                if let caption = figure.caption {
                    if let url = figure.creditURL {
                        Button { openArticleLink(url) } label: {
                            Text(caption).font(NuriTheme.font(13)).foregroundColor(NuriTheme.accent)
                        }.buttonStyle(.plain)
                    } else {
                        Text(caption).font(NuriTheme.font(13)).foregroundColor(NuriTheme.secondary)
                    }
                }
            }
        }
    }

    // The feed artwork may reuse the first step or chapter illustration.
    // In the reader each image appears only at its owning block.
    private func tips(_ article: ForYouArticle) -> some View {
        let points = article.sections.filter { $0.role == "step" }
        return VStack(alignment: .leading, spacing: 16) {
            sourceIntro(article)
            if let intro = article.sections.first(where: { $0.role == "intro" }) {
                readingText(intro)
                readingImages(intro.figures)
            }
            VStack(spacing: 0) {
                ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                    HStack(alignment: .top, spacing: 12) {
                        Text(String(format: "%02d", index + 1)).font(NuriTheme.font(14, bold: true))
                            .foregroundColor(NuriTheme.accent).frame(width: 28, height: 28)
                            .background(NuriTheme.accent.opacity(0.13), in: Circle())
                        VStack(alignment: .leading, spacing: 8) {
                            if let title = point.title {
                                Text(title).font(NuriTheme.font(18, bold: true)).fixedSize(horizontal: false, vertical: true)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            readingText(point)
                            readingImages(point.figures)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, index == points.count - 1 ? 0 : 21)
                    }.background(alignment: .topLeading) {
                        if index < points.count - 1 {
                            Rectangle().fill(NuriTheme.accent.opacity(0.2)).frame(width: 1)
                                .padding(.top, 36).padding(.bottom, 8).padding(.leading, 14)
                        }
                    }
                }
            }
            if let note = article.sections.last, note.role == "caution" { readingText(note); readingImages(note.figures) }
        }.modifier(CardSurface())
    }

    @ViewBuilder private func longArticle(_ article: ForYouArticle) -> some View {
        let groups = chapters(article)
        VStack(alignment: .leading, spacing: 16) {
            sourceIntro(article)
            if let intro = article.sections.first(where: { $0.role == "intro" }) {
                readingImages(intro.figures)
                readingText(intro)
            } else if let image = article.item.image, !article.sections.contains(where: { $0.images.contains(image) }) {
                poster(image)
            }
            VStack(spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    if let first = group.first, let title = first.title {
                        Divider().overlay(NuriTheme.accent.opacity(0.2))
                        chapter(group, title: title, index: index)
                    } else {
                        chapterContent(group)
                    }
                }
            }
        }.modifier(CardSurface())
        if let summary = article.sections.last, summary.role == "summary" {
            VStack(alignment: .leading, spacing: 14) {
                Text(summary.title ?? language.copy("Summary", "文章小结", "文章小結"))
                    .font(NuriTheme.font(24, bold: true, serif: true)).foregroundColor(NuriTheme.title)
                    .accessibilityAddTraits(.isHeader)
                readingText(summary)
                readingImages(summary.figures)
            }.modifier(CardSurface())
        }
    }

    private func chapter(_ group: [ForYouArticle.Section], title: String, index: Int) -> some View {
        let expanded = !collapsed.contains(index)
        let key = group.first?.sectionID.map { "push.read.chapter." + $0 } ?? "chapter-\(index)"
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                    if expanded { collapsed.insert(index) } else { collapsed.remove(index) }
                }
            } label: {
                HStack(spacing: 10) {
                    Text(title).font(NuriTheme.font(18, bold: true)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    NuriIcon(name: expanded ? "minus" : "plus", size: 16)
                        .frame(width: 28, height: 28)
                        .background((expanded ? NuriTheme.accent : NuriTheme.ink).opacity(expanded ? 0.15 : 0.07), in: Circle())
                }.padding(.vertical, 8).frame(minHeight: 66)
                    .foregroundColor(NuriTheme.ink).contentShape(Rectangle()).transaction { $0.animation = nil }
            }.buttonStyle(StableButtonStyle()).accessibilityIdentifier(key)
                .accessibilityValue(expanded ? language.copy("Expanded", "已展开", "已展開") : language.copy("Collapsed", "已收拢", "已收攏"))
            if expanded { chapterContent(group).transition(.identity) }
        }
    }

    private func chapterContent(_ group: [ForYouArticle.Section]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(group.enumerated()), id: \.offset) { _, section in
                readingText(section)
                readingImages(section.figures)
            }
        }.padding(.bottom, 20)
    }

}

private struct P01ReadingView: View {
    private struct SourceSelection: Identifiable {
        let id = UUID()
        let links: [ForYouArticle.Source]
        var paragraph = false
    }
    @State private var selectedFigure: ForYouArticle.Figure?
    @State private var activeSources: SourceSelection?
    @Environment(\.openURL) private var openURL
    let reading: P01Reading
    let service: ForYouService
    private var language: ForYouLanguage { service.language }
    let autoplay: Bool
    let onUnauthorized: () -> Void
    let onExit: () -> Void
    @Environment(\.scenePhase) private var phase
    @StateObject private var voice = PushLocalVoice()
    @State private var started = false

    private func play() {
        voice.play(reading.paragraphs(language).flatMap { $0.components(separatedBy: "\n\n") },
                   service: service, onUnauthorized: onUnauthorized)
    }
    private func beginIfNeeded() {
        guard autoplay, !started, phase == .active else { return }
        started = true
        play()
    }

    var body: some View {
        let article = reading.edition.make(reading.preview(language), language)
        VStack(spacing: 0) {
            PushNavigationRow(title: language.pageTitle, label: language.copy("Back", "返回", "返回"),
                              identifier: "push-local-back") {
                voice.stop()
                onExit()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(reading.caption(language))
                            .font(NuriTheme.font(13)).foregroundStyle(NuriTheme.secondary)
                        Spacer()
                        Button {
                            if voice.speaking { voice.stop() } else { play() }
                        } label: {
                            Label(voice.speaking ? language.copy("Stop", "停止", "停止")
                                  : language.copy("Listen", "听全文", "聽全文"),
                                  systemImage: voice.speaking ? "stop.fill" : "headphones")
                                .font(NuriTheme.font(14)).padding(.horizontal, 12).padding(.vertical, 8)
                                .background(.white.opacity(0.75), in: Capsule())
                                .frame(minHeight: 44)
                        }.buttonStyle(.plain).accessibilityIdentifier("p01-local-listen")
                    }
                    if let message = voice.failureMessage { Text(message) }
                    Text(language.copy("From the sources", "资料摘编", "資料摘編"))
                        .font(NuriTheme.font(13)).foregroundStyle(NuriTheme.secondary)
                    Text(reading.title(language)).font(NuriTheme.font(30, bold: true, serif: true))
                        .foregroundStyle(NuriTheme.title).accessibilityAddTraits(.isHeader)
                    SourcedReadingBody(article: article, language: language, short: reading != .conversation,
                                        selectedFigure: $selectedFigure,
                                        showSources: { activeSources = SourceSelection(links: $0, paragraph: $1) },
                                        openArticleLink: { openURL($0) }, poster: { _ in EmptyView() })
                        .padding(.horizontal, -8)
                }.padding(20)
            }
        }
        .font(NuriTheme.font(16)).foregroundColor(NuriTheme.ink)
        .background { ForYouBackdrop(asset: "PushUnifiedBackdrop") }
        .sheet(item: $selectedFigure) { figure in
            ReadingGallery(article, selected: figure, language: language) { selectedFigure = nil }
        }
        .sheet(item: $activeSources) { selection in
            ReaderSourcesSheet(links: selection.links, reference: article.item.reference,
                               service: ForYouService(token: "", language: language, aiAllowed: false),
                               reading: true, paragraph: selection.paragraph) { activeSources = nil }
                .modifier(PushSheetSize(height: 399))
        }
        .onAppear { beginIfNeeded() }
        .onDisappear { voice.stop() }
#if !NURI_PUBLIC
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in voice.invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceAudioInterrupted)) { _ in voice.stop() }
#endif
        .onChange(of: phase) { state in
            if state == .active { beginIfNeeded() } else { voice.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            if (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                voice.stop()
            }
        }
    }
}

private enum PushLocalPick: String, Sendable, CaseIterable, Codable {
    case audio, echo, bearStory, picnic, hello, soup
    case film, stack, wind, slide, sprout, bear
    case activity, mirror, pattern, picture, goodbye, colors

    static func library(_ filter: PushFilter) -> [Self] {
        // Carousel and topic placement are independent of the feed size.
        switch filter {
        case .podcasts: return [.audio, .echo, .bearStory, .picnic, .hello, .soup]
        case .videos: return [.film, .stack, .wind, .slide, .sprout, .bear]
        case .events: return [.activity, .mirror, .pattern, .picture, .goodbye, .colors]
        case .all, .articles: return []
        }
    }

    var isAudio: Bool { Self.library(.podcasts).contains(self) }
    var isFilm: Bool { Self.library(.videos).contains(self) }

    var coverAsset: String {
        switch self {
        case .audio: return "PushP01Cover1"
        case .echo: return "PushShelfCover2"
        case .bearStory: return "PushShelfCover7"
        case .picnic: return "PushShelfCover5"
        case .hello: return "PushShelfCover6"
        case .soup: return "PushShelfCover1"
        case .film: return "PushShelfCover3"
        case .stack: return "PushShelfCover0"
        case .wind: return "PushShelfCover4"
        case .slide: return "PushShelfCover8"
        case .sprout: return "PushShelfCover5"
        case .bear: return "PushShelfCover7"
        case .activity: return "PushShelfCover1"
        case .mirror: return "PushShelfCover2"
        case .pattern: return "PushShelfCover0"
        case .picture: return "PushP01Topic1"
        case .goodbye: return "PushShelfCover6"
        case .colors: return "PushShelfCover4"
        }
    }

    func heading(_ l: ForYouLanguage) -> String {
        switch self {
        case .audio: return l.copy("Rain sounds", "听见雨声", "聽見雨聲")
        case .echo: return l.copy("Rhythm", "节奏游戏", "節奏遊戲")
        case .bearStory: return l.copy("Picture hunt", "绘本寻宝", "繪本尋寶")
        case .picnic: return l.copy("Guess the sound", "听声猜猜", "聽聲猜猜")
        case .hello: return l.copy("First words", "开口表达", "開口表達")
        case .soup: return l.copy("Pretend play", "想象厨房", "想像廚房")
        case .film: return l.copy("Peekaboo", "躲猫猫", "躲貓貓")
        case .stack: return l.copy("Counting", "一起数数", "一起數數")
        case .wind: return l.copy("Fast and slow", "快与慢", "快與慢")
        case .slide: return l.copy("Motion", "追踪运动", "追蹤運動")
        case .sprout: return l.copy("Growing things", "观察自然", "觀察自然")
        case .bear: return l.copy("Feelings", "看懂表情", "看懂表情")
        case .activity: return l.copy("Shape hunt", "寻找形状", "尋找形狀")
        case .mirror: return l.copy("Mirror game", "镜子游戏", "鏡子遊戲")
        case .pattern: return l.copy("Patterns", "寻找规律", "尋找規律")
        case .picture: return l.copy("Shared reading", "亲子共读", "親子共讀")
        case .goodbye: return l.copy("Goodbye ritual", "告别练习", "告別練習")
        case .colors: return l.copy("Color search", "寻找颜色", "尋找顏色")
        }
    }

    func label(_ l: ForYouLanguage) -> String {
        if isFilm { return l.copy("Animated short", "亲子短片", "親子短片") }
        if isAudio { return l.copy("Family audio", "亲子音频", "親子音訊") }
        return l.copy("Family activity", "居家亲子活动", "居家親子活動")
    }

    func title(_ l: ForYouLanguage) -> String {
        switch self {
        case .activity: return l.copy("A shape hunt at home", "在家找一找，哪里藏着圆？", "在家找一找，哪裡藏著圓？")
        case .film: return l.copy("Where did the star hide?", "小星星躲在哪朵云里？", "小星星躲在哪朵雲裡？")
        case .audio: return l.copy("Make a tiny rainstorm", "听一听，小雨变大雨", "聽一聽，小雨變大雨")
        case .echo: return l.copy("Can you echo my claps?", "谁来接住我的拍手声？", "誰來接住我的拍手聲？")
        case .bearStory: return l.copy("Can you find Bear in the book?", "绘本里的小熊在哪里？", "繪本裡的小熊在哪裡？")
        case .picnic: return l.copy("Whose call is that?", "听一听，哪种动物在叫？", "聽一聽，哪種動物在叫？")
        case .hello: return l.copy("How do we greet a new friend?", "见到新朋友，怎么打招呼？", "見到新朋友，怎麼打招呼？")
        case .soup: return l.copy("What’s in your pretend kitchen?", "小厨房里，你在搅拌什么？", "小廚房裡，你在攪拌什麼？")
        case .stack: return l.copy("How tall can our tower grow?", "积木塔能搭多高？", "積木塔能搭多高？")
        case .wind: return l.copy("What makes the pinwheel turn?", "风车什么时候转得快？", "風車什麼時候轉得快？")
        case .slide: return l.copy("Where will the ball roll?", "小球会滚到哪里？", "小球會滾到哪裡？")
        case .sprout: return l.copy("What changes as a plant grows?", "小芽长大了，哪里变了？", "小芽長大了，哪裡變了？")
        case .bear: return l.copy("How does Bear feel?", "小熊的表情变了吗？", "小熊的表情變了嗎？")
        case .mirror: return l.copy("Can you copy my moves?", "你能变成我的镜子吗？", "你能變成我的鏡子嗎？")
        case .pattern: return l.copy("What comes after the blue block?", "蓝积木后面该放哪一块？", "藍積木後面該放哪一塊？")
        case .picture: return l.copy("Make up a new ending", "给绘本换个结局", "給繪本換個結局")
        case .goodbye: return l.copy("Invent a secret goodbye", "一起设计告别暗号", "一起設計告別暗號")
        case .colors: return l.copy("Can you guess by color?", "说出颜色，猜猜是哪样东西？", "說出顏色，猜猜是哪樣東西？")
        }
    }

    // The original activity is a reading link, never a remote playback
    // endpoint or the origin of the app's illustrations, narration or film.
    var activitySource: (publisher: String, title: String, url: URL?) {
        switch self {
        case .audio:
            return ("Sesame Workshop", "Sounds of Rain",
                    URL(string: "https://sesameworkshop.org/wp-content/uploads/2025/09/SW25_NSF_KIT-1_SoundsofRain.pdf"))
        case .echo, .activity:
            return ("Sesame Workshop", "Math All Day Long",
                    URL(string: "https://sesameworkshop.org/resources/math-throughout-school/"))
        case .bearStory:
            return ("Centers for Disease Control and Prevention", "Milestones by 2 Years",
                    URL(string: "https://www.cdc.gov/act-early/milestones/2-years.html"))
        case .picnic:
            return ("UNICEF Parenting", "Screen-free activities for children",
                    URL(string: "https://www.unicef.org/parenting/child-care/screen-free-activities"))
        case .hello:
            return ("Sesame Workshop", "Hello Song",
                    URL(string: "https://sesameworkshop.org/resources/hello-song/"))
        case .soup, .film:
            return ("Center on the Developing Child at Harvard University", "5 Games to Play with Toddlers (18 months)",
                    URL(string: "https://developingchild.harvard.edu/wp-content/uploads/2024/12/5-Games-to-Play-with-Toddlers_18_months.pdf"))
        case .stack:
            return ("Centers for Disease Control and Prevention", "Milestones by 15 Months",
                    URL(string: "https://www.cdc.gov/act-early/milestones/15-months.html"))
        case .wind:
            return ("Early Science Matters", "Pinwheel Power in the Wind",
                    URL(string: "https://earlysciencematters.org/lessons/pinwheel-power-in-the-wind/"))
        case .slide:
            return ("Early Science Matters", "Slide Experiments",
                    URL(string: "https://earlysciencematters.org/lessons/slide-experiments/"))
        case .sprout:
            return ("Early Science Matters", "Plant Journal",
                    URL(string: "https://earlysciencematters.org/lessons/plant-journal/"))
        case .bear:
            return ("Sesame Workshop", "Let’s Play a Game: Feelings Detective",
                    URL(string: "https://sesameworkshop.org/resources/lets-play-a-game-feelings-detective/"))
        case .mirror:
            return ("The University of Texas at Austin · Drama-Based Pedagogy", "Mirrors",
                    URL(string: "https://dbp.theatredance.utexas.edu/teaching-strategies/mirrors"))
        case .pattern:
            return ("Early Math Counts", "The Attributes of Patterns",
                    URL(string: "https://earlymathcounts.org/the-attributes-of-patterns/"))
        case .picture:
            return ("Reading Rockets", "101 Activities to Engage Young Readers Around Books",
                    URL(string: "https://www.readingrockets.org/topics/activities/articles/101-activities-engage-young-readers-around-books"))
        case .goodbye:
            return ("Sesame Workshop", "See You Later Alligator",
                    URL(string: "https://sesameworkshop.org/resources/see-you-later-alligator/"))
        case .colors:
            return ("American Academy of Pediatrics", "Screen-Free Road Trip Activities for Kids of All Ages",
                    URL(string: "https://www.healthychildren.org/English/family-life/power-of-play/Pages/Road-Trip-Play-Ideas-for-Backseat-Fun.aspx"))
        }
    }

    func lines(_ l: ForYouLanguage) -> [String] {
        switch self {
        case .audio:
            return [
                l.copy("Clap softly. Can you make it sound like light rain?", "轻轻拍手，听起来像不像小雨？", "輕輕拍手，聽起來像不像小雨？"),
                l.copy("Clap a little faster and louder as the rain picks up.", "雨点密起来了。拍得快一点，再响一点。", "雨點密起來了。拍得快一點，再響一點。"),
                l.copy("For a downpour, pat your knees and stamp your feet.", "下大雨啦！拍拍膝盖，跺跺脚。", "下大雨啦！拍拍膝蓋，跺跺腳。"),
                l.copy("Now let the rain fade. Pat your knees, then clap more and more softly until you stop.", "雨小了。换回拍膝盖，再慢慢拍手，越拍越轻，直到雨停。", "雨小了。換回拍膝蓋，再慢慢拍手，越拍越輕，直到雨停。")
            ]
        case .echo:
            return [
                l.copy("Clap once. Give your partner a turn to copy you.", "拍一下手，等对方也拍一下。", "拍一下手，等對方也拍一下。"),
                l.copy("Try two slow claps. Can your partner match them?", "再慢慢拍两下。对方能跟上这个节奏吗？", "再慢慢拍兩下。對方能跟上這個節奏嗎？"),
                l.copy("Try the same two claps a little faster.", "还是拍两下，这次快一点。", "還是拍兩下，這次快一點。"),
                l.copy("Switch leaders. Let your partner clap a rhythm for you to copy.", "交换一下。对方来拍一段节奏，你来当回声。", "交換一下。對方來拍一段節奏，你來當回聲。")
            ]
        case .bearStory:
            return [
                l.copy("Pick a picture book with a bear in it. Open it together.", "找一本画着小熊的绘本，一起翻开。", "找一本畫著小熊的繪本，一起翻開。"),
                l.copy("Look at the picture. Where’s the bear?", "看看这幅画，小熊在哪里？", "看看這幅畫，小熊在哪裡？"),
                l.copy("Can you point to the bear on the page?", "伸出手指，指一指画里的小熊。", "伸出手指，指一指畫裡的小熊。"),
                l.copy("Turn the page. Name something you see and invite your child to point to it.", "翻到下一页。说出图里一样东西的名字，请孩子指给你看。", "翻到下一頁。說出圖裡一樣東西的名字，請孩子指給你看。")
            ]
        case .picnic:
            return [
                l.copy("Think of an animal you both know. Keep its name a secret.", "想一种你们都认识的动物，先别说出名字。", "想一種你們都認識的動物，先別說出名字。"),
                l.copy("Make the sound it makes.", "学一学这种动物的叫声。", "學一學這種動物的叫聲。"),
                l.copy("Can your partner guess the animal just by listening?", "只听声音，对方能猜出是哪种动物吗？", "只聽聲音，對方能猜出是哪種動物嗎？"),
                l.copy("Now switch. Listen to your partner’s animal call and make a guess.", "交换一下，听听对方学的叫声，这次你来猜。", "交換一下，聽聽對方學的叫聲，這次你來猜。")
            ]
        case .hello:
            return [
                l.copy("Imagine meeting someone for the first time. Lift a hand and wave.", "假装第一次见面。举起手，朝对方挥一挥。", "假裝第一次見面。舉起手，朝對方揮一揮。"),
                l.copy("Say hello and introduce yourself by name.", "打声招呼，告诉对方你的名字。", "打聲招呼，告訴對方你的名字。"),
                l.copy("Ask your new friend what their name is. Give them a turn to answer.", "问问新朋友叫什么名字，等他回答。", "問問新朋友叫什麼名字，等他回答。"),
                l.copy("Talk about how it feels to meet someone new. Excited? A little nervous?", "聊聊见到新朋友时的心情。很兴奋？还是有点紧张？", "聊聊見到新朋友時的心情。很興奮？還是有點緊張？")
            ]
        case .soup:
            return [
                l.copy("Let’s play kitchen. Imagine a bowl in front of you.", "一起玩小厨房的游戏。想象面前放着一只碗。", "一起玩小廚房的遊戲。想像面前放著一隻碗。"),
                l.copy("Pretend to hold a spoon and stir the food in your bowl.", "假装拿着勺子，搅一搅碗里的食物。", "假裝拿著湯匙，攪一攪碗裡的食物。"),
                l.copy("Ask your little cook what they’re stirring.", "问问小厨师，碗里搅的是什么？", "問問小廚師，碗裡攪的是什麼？"),
                l.copy("Follow the cook’s lead. What shall we do next?", "跟着小厨师的主意玩下去。接下来要做什么呢？", "跟著小廚師的主意玩下去。接下來要做什麼呢？")
            ]
        case .film:
            return [
                l.copy("Watch the star move.", "看小星星往哪里跑。", "看小星星往哪裡跑。"),
                l.copy("Point to the cloud hiding it.", "指一指，哪朵云把它藏起来了？", "指一指，哪朵雲把它藏起來了？"),
                l.copy("There it is, on the left!", "看，它在左边！", "看，它在左邊！"),
                l.copy("You found it on the right!", "这次在右边！", "這次在右邊！"),
                l.copy("It’s in the middle!", "这次在中间！", "這次在中間！")
            ]
        case .stack:
            return [
                l.copy("Watch the red block land.", "看，红积木落下来了。", "看，紅積木落下來了。"),
                l.copy("The yellow block goes on top. How many now?", "上面又叠了一块黄积木。现在有几块？", "上面又疊了一塊黃積木。現在有幾塊？"),
                l.copy("Here comes the blue one. Count from the bottom.", "蓝积木来了。从下面开始数一数。", "藍積木來了。從下面開始數一數。")
            ]
        case .wind:
            return [
                l.copy("Find the yellow blade as the pinwheel turns.", "风车慢慢转，找找黄色的叶片。", "風車慢慢轉，找找黃色的葉片。"),
                l.copy("Watch the yellow blade. Is it moving faster now?", "看着黄色叶片。它转得更快了吗？", "看著黃色葉片。它轉得更快了嗎？"),
                l.copy("It’s slowing down. Where will the blade stop?", "慢下来了。叶片会停在哪里？", "慢下來了。葉片會停在哪裡？")
            ]
        case .slide:
            return [
                l.copy("Look at the ball at the top. Where do you think it will stop?", "看看滑梯顶上的球。猜猜它会停在哪里？", "看看溜滑梯頂上的球。猜猜它會停在哪裡？"),
                l.copy("Follow the white dot as the ball rolls down.", "小球往下滚，跟着白点看一看。", "小球往下滾，跟著白點看一看。"),
                l.copy("How far does the ball roll across the grass?", "小球在草地上又滚了多远？", "小球在草地上又滾了多遠？")
            ]
        case .sprout:
            return [
                l.copy("Watch the rain. We’ll see the plant grow in fast motion.", "下雨了。接下来我们快进看植物生长。", "下雨了。接下來我們快轉看植物生長。"),
                l.copy("How has the green shoot changed?", "绿色的小芽有什么变化？", "綠色的小芽有什麼變化？"),
                l.copy("Spot the leaves and the flower. Which appeared first?", "找找叶子和花。哪个先出现？", "找找葉子和花。哪個先出現？")
            ]
        case .bear:
            return [
                l.copy("Look at Bear’s mouth. How might Bear feel?", "看看小熊的嘴角。它的心情可能怎么样？", "看看小熊的嘴角。牠的心情可能怎麼樣？"),
                l.copy("A heart floats by. What do you notice about Bear’s eyes?", "爱心飘过来。小熊的眼睛有什么变化？", "愛心飄過來。小熊的眼睛有什麼變化？"),
                l.copy("Try smiling like Bear. How is your smile different?", "学学小熊的笑脸。你的笑容跟它有什么不同？", "學學小熊的笑臉。你的笑容跟牠有什麼不同？")
            ]
        case .activity:
            return [
                l.copy("Turn clean-up time into a shape hunt. Start with circles.", "收拾东西时，一起玩找形状的游戏。先找圆形。", "收拾東西時，一起玩找形狀的遊戲。先找圓形。"),
                l.copy("Look around. Can you point to something round, like a plate?", "看看四周，能指一指圆形的东西吗？比如一个圆盘子。", "看看四周，能指一指圓形的東西嗎？比如一個圓盤子。"),
                l.copy("Try a rectangle next. Where can you see one on a book?", "再找长方形。书的哪个地方是长方形？", "再找長方形。書的哪個地方是長方形？")
            ]
        case .mirror:
            return [
                l.copy("Face each other. Decide who will move first and who will be the mirror.", "两人面对面，商量好谁先做动作，谁来当镜子。", "兩人面對面，商量好誰先做動作，誰來當鏡子。"),
                l.copy("Try brushing your teeth in slow motion. Can the mirror keep up?", "慢慢做出刷牙的动作，看看镜子能不能跟上。", "慢慢做出刷牙的動作，看看鏡子能不能跟上。"),
                l.copy("Switch roles. Follow the other person’s movements without speaking.", "交换角色，不说话，跟着对方一起动。", "交換角色，不說話，跟著對方一起動。")
            ]
        case .pattern:
            return [
                l.copy("Line up blocks in pairs, red then blue, red then blue.", "红积木、蓝积木，红积木、蓝积木，照这个顺序排成一行。", "紅積木、藍積木，紅積木、藍積木，照這個順序排成一行。"),
                l.copy("Make a matching row underneath. What comes after the last blue block?", "在下面照样排一行。最后一块蓝积木后面，该接什么颜色？", "在下面照樣排一行。最後一塊藍積木後面，該接什麼顏色？"),
                l.copy("Keep the pattern going. Now let your child start a new one for you to finish.", "接着排下去。再请孩子想一种新排法，你来接。", "接著排下去。再請孩子想一種新排法，你來接。")
            ]
        case .picture:
            return [
                l.copy("Choose a picture book and look at how the story ends.", "选一本绘本，一起看看故事最后发生了什么。", "選一本繪本，一起看看故事最後發生了什麼。"),
                l.copy("Who is in the story? Where are they? What has happened so far?", "故事里都有谁？他们在哪里？之前发生了什么？", "故事裡都有誰？他們在哪裡？之前發生了什麼？"),
                l.copy("Draw or write a different ending that still fits those characters and events.", "想一个和这些角色、情节相符的新结局，画下来或写下来。", "想一個和這些角色、情節相符的新結局，畫下來或寫下來。")
            ]
        case .goodbye:
            return [
                l.copy("Choose a goodbye gesture together. Try a fist bump or a high five.", "一起选个告别手势。试试碰拳，或者击掌。", "一起選個告別手勢。試試碰拳，或者擊掌。"),
                l.copy("Add a special handshake or a short rhyme.", "配上一个特别的握手动作，或一句押韵的短句。", "配上一個特別的握手動作，或一句押韻的短句。"),
                l.copy("Practice your goodbye together. Use it again the next time you part.", "一起练一练，下次分别时就用这个暗号。", "一起練一練，下次分別時就用這個暗號。")
            ]
        case .colors:
            return [
                l.copy("Pick something you can both see. Keep its name to yourself.", "选一样你们都能看见的东西，先不说名字。", "選一樣你們都能看見的東西，先不說名字。"),
                l.copy("Say what color it is. Let the other person guess.", "说出它的颜色，让对方猜猜是什么。", "說出它的顏色，讓對方猜猜是什麼。"),
                l.copy("If they need another clue, describe its shape. Now trade places.", "还没猜到的话，再说说它的形状。然后交换角色。", "還沒猜到的話，再說說它的形狀。然後交換角色。")
            ]
        }
    }
}

// Thumbnails use the curated artwork. Playback is a vector scene driven by monotonic time.
private struct PushLocalCover: View {
    let pick: PushLocalPick
    var time: Double? = nil
    private var shades: [Color] {
        switch pick {
        case .film: return [Color(red: 0.28, green: 0.25, blue: 0.52), Color(red: 0.91, green: 0.65, blue: 0.79)]
        case .bear, .stack: return [Color(red: 1, green: 0.92, blue: 0.78), Color(red: 0.97, green: 0.76, blue: 0.73)]
        default: return [Color(red: 0.67, green: 0.83, blue: 0.96), Color(red: 0.95, green: 0.97, blue: 0.84)]
        }
    }
    var body: some View {
        if let time, pick.isFilm {
            Canvas { context, size in
                let scale = min(size.width / 300, size.height / 180)
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -150, y: -90)
                PushShortScene(context: context, t: time).draw(pick)
            }
            .background(LinearGradient(colors: shades, startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipped().accessibilityHidden(true)
        } else {
            Color.clear.overlay { Image(pick.coverAsset).resizable().scaledToFill() }
                .clipped().accessibilityHidden(true)
        }
    }
}

private struct PushShortScene {
    let context: GraphicsContext
    let t: Double
    private let gold = Color(red: 1, green: 0.83, blue: 0.38)
    private let rose = Color(red: 0.94, green: 0.43, blue: 0.52)
    private let green = Color(red: 0.27, green: 0.64, blue: 0.44)
    private let blue = Color(red: 0.38, green: 0.59, blue: 0.89)

    func draw(_ pick: PushLocalPick) {
        switch pick {
        case .film: star()
        case .stack: tower()
        case .wind: pinwheel()
        case .slide: hill()
        case .sprout: garden()
        case .bear: teddy()
        default: break
        }
    }

    private func progress(_ start: Double, _ seconds: Double) -> Double {
        min(1, max(0, (t - start) / seconds))
    }

    private func line(_ x: Double, _ y: Double, _ u: Double, _ v: Double, _ width: Double, _ color: Color) {
        var path = Path()
        path.move(to: CGPoint(x: x, y: y))
        path.addLine(to: CGPoint(x: u, y: v))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    func oval(_ x: Double, _ y: Double, _ r: Double, _ h: Double, _ color: Color) {
        context.fill(Path(ellipseIn: CGRect(x: x-r, y: y-h, width: 2*r, height: 2*h)), with: .color(color))
    }
    func cloud(_ x: Double, _ y: Double, _ r: Double, _ color: Color) {
        oval(x, y, r, r * 0.4, color)
        oval(x-r*0.5, y-r*0.18, r*0.42, r*0.42, color)
        oval(x+r*0.1, y-r*0.38, r*0.55, r*0.55, color)
        oval(x+r*0.63, y-r*0.12, r*0.33, r*0.33, color)
    }
    func face(_ x: Double, _ y: Double) {
        for s: Double in [-1, 1] {
            oval(x+s*11, y+5, 3, 2, rose)
            oval(x+s*8, y, 1.9, 2.7, NuriTheme.title)
        }
        var path = Path()
        path.move(to: CGPoint(x: x-3, y: y+3))
        path.addQuadCurve(to: CGPoint(x: x+3, y: y+3), control: CGPoint(x: x, y: y+8))
        context.stroke(path, with: .color(NuriTheme.title), lineWidth: 1.8)
    }

    private func star() {
        for i in 0..<25 {
            let x = Double(i * 73 % 300) + sin(t * 0.4 + Double(i)) * 5
            let y = Double(i * 31 % 180)
            let r: Double = i % 3 == 0 ? 2 : 1
            oval(x, y, r, r, .white.opacity(0.6))
        }
        cloud(34 + sin(t*0.53)*15, 65, 35, .white.opacity(0.1))
        cloud(257 - sin(t*0.48)*18, 42, 41, .white.opacity(0.1))
        let round = min(Int(t/7), 2)
        let phase = t - Double(round)*7
        func ramp(_ start: Double, _ length: Double) -> Double {
            let u = min(1, max(0, (phase-start)/length))
            return u*u*(3-2*u)
        }
        let goal = [57.0, 243.0, 150.0][round]
        let x = 150 + (goal-150)*(ramp(0.2, 1.7)-ramp(5.9, 1.1)) + sin(phase * .pi)*12*(1-ramp(0, 2))
        let hide = ramp(1.8, 0.75) - ramp(4.5, 0.85)
        let y = 57 + hide*81 + 4*sin(t*2 * .pi / 3)
        let r = 37 - hide*19
        oval(x, y, r+10, r+10, .white.opacity(0.12))
        var star = Path()
        for i in 0..<10 {
            let a = Double(i)*Double.pi/5 - Double.pi/2 + 0.14*sin(t*2)
            let d = i%2 == 0 ? r : r*0.59
            let point = CGPoint(x: x+cos(a)*d, y: y+sin(a)*d)
            if i == 0 { star.move(to: point) } else { star.addLine(to: point) }
        }
        star.closeSubpath()
        context.stroke(star, with: .color(gold), style: StrokeStyle(lineWidth: 6, lineJoin: .round))
        context.fill(star, with: .color(gold))
        face(x, y)
        for center in [57.0, 150.0, 243.0] {
            cloud(center, 144 + 2*sin(t+center), 45, .white)
        }
    }

    private func tower() {
        oval(150, 155, 100, 10, NuriTheme.title.opacity(0.1))
        let colors = [rose, gold, blue]
        for i in 0..<3 {
            let start = Double(i) * 7
            guard t >= start else { continue }
            let approach = progress(start, 2.4)
            let drop = progress(start + 2.4, 0.95)
            let bottom = 114.0 - Double(i) * 42
            let x = 129 + (i == 1 ? 85.0 : -85.0) * (1 - approach) * (1 - approach)
            let y = 7 + (bottom - 7) * drop * drop
            let rect = CGRect(x: x, y: y, width: 42, height: 42)
            context.fill(Path(roundedRect: rect, cornerRadius: 6), with: .color(colors[i]))
            line(x + 7, y + 6, x + 34, y + 6, 2, .white.opacity(0.45))
            face(x + 21, y + 21)
        }
    }

    private func pinwheel() {
        cloud(36 + t * 2, 63, 30, .white.opacity(0.8))
        cloud(258 - t, 36, 27, .white.opacity(0.6))
        line(150, 82, 150, 179, 6, .brown)
        let a = min(7, t)
        let b = min(7, max(0, t - 7))
        let c = min(5, max(0, t - 14))
        let theta = 0.55 * a + 0.55 * b + 0.16 * b * b + 2.79 * c * (1 - c / 10)
        let colors = [gold, rose, blue, green]
        for i in 0..<4 {
            let angle = theta + Double(i) * .pi / 2
            func point(_ u: Double, _ v: Double) -> CGPoint {
                CGPoint(x: 150 + cos(angle) * u - sin(angle) * v,
                        y: 82 + sin(angle) * u + cos(angle) * v)
            }
            var blade = Path()
            blade.move(to: point(0, 0))
            blade.addLine(to: point(63, -12))
            blade.addQuadCurve(to: point(0, 0), control: point(42, 56))
            context.fill(blade, with: .color(colors[i]))
            line(point(7, 0).x, point(7, 0).y, point(54, -8).x, point(54, -8).y, 2, .white.opacity(0.4))
        }
        oval(150, 82, 8, 8, .white)
    }

    private func hill() {
        cloud(210 - t, 52, 40, .white.opacity(0.75))
        oval(150, 193, 280, 58, green)
        line(35, 55, 35, 143, 8, .white)
        line(14, 55, 50, 55, 10, gold)
        line(50, 55, 180, 143, 10, gold)
        let down = progress(7, 7)
        let flat = progress(14, 4.5)
        let x = 50 + 130 * down * down + 85 * flat * (2 - flat)
        let y = 34 + 88 * down * down + 4 * flat
        oval(x, y, 16, 16, rose)
        let angle = (x - 50) / 16
        oval(x + cos(angle) * 9, y + sin(angle) * 9, 4, 4, .white)
    }

    private func garden() {
        oval(150, 188, 185, 49, green.opacity(0.7))
        if t < 7 {
            cloud(150, 49, 53, .white)
            for i in 0..<9 {
                let phase = (t * 0.75 + Double(i) * 0.23).truncatingRemainder(dividingBy: 1)
                let y = 78 + 55 * phase * phase
                oval(94 + Double(i) * 14, y, 2, 5, blue)
            }
        } else {
            oval(239, 37, 22, 22, gold)
            let y = 145 - 89 * progress(7, 7)
            line(150, 145, 150, y, 7, green)
            let leaf = progress(14, 2)
            for sign in [-1.0, 1.0] {
                oval(150 + sign * leaf * 22, y + 23, 22 * leaf, 10 * leaf, green)
            }
            let bloom = progress(16, 2)
            for i in 0..<6 {
                let angle = Double(i) * .pi / 3
                oval(150 + cos(angle) * bloom * 18, y + sin(angle) * bloom * 18, bloom * 12, bloom * 12, rose)
            }
            oval(150, y, 10 * bloom, 10 * bloom, gold)
        }
    }

    private func teddy() {
        let fur = Color(red: 0.81, green: 0.55, blue: 0.31)
        let look = progress(7, 3) - progress(14, 2)
        let smile = progress(14, 2)
        for sign in [-1.0, 1.0] {
            oval(132 + sign * 43, 49, 23, 23, fur)
            oval(132 + sign * 43, 49, 14, 14, rose.opacity(0.7))
        }
        oval(132, 96, 67, 61, fur)
        oval(132, 115, 33, 25, .white.opacity(0.78))
        for sign in [-1.0, 1.0] {
            oval(132 + sign * 25, 85, 5, 6 + look * 4, NuriTheme.title)
            oval(132 + sign * 42, 103, 10, 6, rose)
        }
        oval(132, 104, 8, 5, NuriTheme.title)
        var mouth = Path()
        mouth.move(to: CGPoint(x: 119, y: 123))
        mouth.addQuadCurve(to: CGPoint(x: 145, y: 123), control: CGPoint(x: 132, y: 112 + 25 * smile))
        context.stroke(mouth, with: .color(NuriTheme.title), lineWidth: 3)
        if t >= 7 {
            let p = progress(7, 6)
            let x = 308 - 77 * p
            let y = 123 - 63 * p + 4 * sin(t * 2)
            var heart = Path()
            heart.move(to: CGPoint(x: x, y: y + 20))
            for sign in [1.0, -1.0] {
                heart.addCurve(to: CGPoint(x: x, y: sign > 0 ? y : y + 20),
                               control1: CGPoint(x: x + sign * (sign > 0 ? 38 : 18), y: sign > 0 ? y - 5 : y - 26),
                               control2: CGPoint(x: x + sign * (sign > 0 ? 18 : 38), y: sign > 0 ? y - 26 : y - 5))
            }
            context.fill(heart, with: .color(rose))
        }
    }
}

#if NURI_PUBLIC
private final class PushLocalVoice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var speaking = false
    @Published var failureMessage: String?
    @Published var finished = false
    private let speaker = AVSpeechSynthesizer()
    private var last: AVSpeechUtterance?

    func stop() {
        last = nil
        speaker.stopSpeaking(at: .immediate)
        speaking = false
    }

    func play(_ lines: [String], service: ForYouService, onUnauthorized: @escaping () -> Void) {
        let language = service.language
        stop()
        finished = false
        let locale = language.code == "en" ? "en-US" : language.code
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == locale }
        guard let voice = voices.first(where: { $0.gender == .female }) ?? AVSpeechSynthesisVoice(language: locale) else {
            failureMessage = language.copy("No voice installed for this language.", "设备上没有此语言的语音。", "裝置上沒有此語言的語音。")
            return
        }
        failureMessage = nil
        speaker.usesApplicationAudioSession = false
        speaker.delegate = self
        speaking = true
        let queue = lines.map { line -> AVSpeechUtterance in
            let sentence = AVSpeechUtterance(string: line)
            sentence.voice = voice
            sentence.rate = AVSpeechUtteranceDefaultSpeechRate * 0.88
            sentence.postUtteranceDelay = 1.6
            return sentence
        }
        last = queue.last
        last?.postUtteranceDelay = 0
        for sentence in queue { speaker.speak(sentence) }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard self.last === utterance else { return }
            self.last = nil
            self.speaking = false
            self.finished = true
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if self.last === utterance { self.stop() }
        }
    }
}

#else
// The text is bundled, not the voice. The same grant and part validation
// used for server articles also apply to books and short activity readings.
@MainActor
private final class PushLocalVoice: ObservableObject {
    @Published private(set) var speaking = false
    @Published private(set) var failureMessage: String?
    @Published private(set) var finished = false
    private let player = AlphaSegmentPlayer()
    private var work: Task<Void, Never>?
    private var activeGrant: AlphaVoiceGrant?

    func invalidate() {
        // A config refresh may itself announce that the old provider expired.
        // A pending request has no playable audio until it holds a fresh grant.
        if activeGrant != nil { stop() }
    }

    func stop() {
        work?.cancel()
        work = nil
        activeGrant = nil
        player.stop()
        speaking = false
    }

    func play(_ lines: [String], service: ForYouService, onUnauthorized: @escaping () -> Void) {
        stop()
        finished = false
        failureMessage = nil
        guard service.aiAllowed else {
            failureMessage = AlphaVoiceError.declined.localizedDescription
            return
        }
        speaking = true
        work = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    speaking = false
                    activeGrant = nil
                    work = nil
                }
            }
            do {
                let grant = try await AlphaVoiceAccess.shared.authorize(token: service.token)
                try grant.validate(token: service.token)
                activeGrant = grant
                try await player.play(text: lines.joined(separator: "\n\n"), locale: service.language.code,
                                      token: service.token, grant: grant, started: {})
                try grant.validate(token: service.token)
                finished = true
            } catch AlphaAPIError.unauthorized {
                if !Task.isCancelled { onUnauthorized() }
            } catch {
                guard !Task.isCancelled else { return }
                failureMessage = (error as? AlphaVoiceError)?.localizedDescription ??
                    service.language.copy("Narration unavailable. Try again.", "朗读暂不可用，请重试。", "朗讀暫不可用，請重試。")
            }
        }
    }
}
#endif

private struct PushLocalReader: View {
    let pick: PushLocalPick
    let service: ForYouService
    private var language: ForYouLanguage { service.language }
    let autoplay: Bool
    let onUnauthorized: () -> Void
    let onExit: () -> Void
    @Environment(\.scenePhase) private var phase
    @StateObject private var voice = PushLocalVoice()
    @State private var elapsed = 0.0
    @State private var opened = false
    @State private var completed: Set<Int> = []
    @State private var started: TimeInterval?
    private let duration = 21.0

    private var position: TimeInterval {
        min(duration, elapsed + (started.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0))
    }

    private func stop() {
        voice.stop()
        elapsed = position
        started = nil
    }

    private func openOnce() {
        guard !opened, phase == .active else { return }
        opened = true
        if pick.isAudio || (autoplay && !pick.isFilm) {
            voice.play(pick.lines(language), service: service, onUnauthorized: onUnauthorized)
        } else if pick.isFilm && autoplay {
            started = ProcessInfo.processInfo.systemUptime
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PushNavigationRow(title: pick.label(language), label: language.copy("Back", "返回", "返回"),
                              identifier: "push-local-back") {
                stop()
                onExit()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(pick.title(language)).font(NuriTheme.font(28, bold: true, serif: true))
                        .foregroundStyle(NuriTheme.title).accessibilityAddTraits(.isHeader)
                    if pick.isFilm {
                        filmPlayer
                        adaptationLink
                    } else {
                        PushLocalCover(pick: pick).frame(height: 200).clipShape(RoundedRectangle(cornerRadius: 24))
                        control(voice.speaking, voice.finished, audio: true) {
                            if voice.speaking { voice.stop() }
                            else { voice.play(pick.lines(language), service: service, onUnauthorized: onUnauthorized) }
                        }
                        adaptationLink
                        if let message = voice.failureMessage { Text(message) }
                        VStack(alignment: .leading, spacing: 20) {
                            ForEach(Array(pick.lines(language).enumerated()), id: \.offset) { index, text in
                                if pick.isAudio {
                                    step(index, text)
                                } else {
                                    Button {
                                        if !completed.insert(index).inserted { completed.remove(index) }
                                    } label: {
                                        step(index, text)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityValue(completed.contains(index)
                                        ? language.copy("Done", "已完成", "已完成")
                                        : language.copy("Not done", "未完成", "未完成"))
                                    .accessibilityIdentifier("push-activity-step-\(index)")
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                            .background { ForYouSurface(radius: 24) }
                    }
                }.padding(20)
            }
        }
        .font(NuriTheme.font(16)).foregroundColor(NuriTheme.ink)
        .background { ForYouBackdrop(asset: "PushUnifiedBackdrop") }
        .onAppear { openOnce() }
        .onDisappear { stop() }
#if !NURI_PUBLIC
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceInvalidated)) { _ in voice.invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: .alphaVoiceAudioInterrupted)) { _ in voice.stop() }
#endif
        .onChange(of: phase) { state in
            if state == .active { openOnce() } else { stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue { stop() }
        }
    }

    @ViewBuilder private var adaptationLink: some View {
        let source = pick.activitySource
        if let url = source.url {
            let description = pick.isFilm
                ? language.copy("Animation adapted from", "动画改编自", "動畫改編自")
                : language.copy("Activity adapted from", "活动改编自", "活動改編自")
            Link(destination: url) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(description + " · " + source.publisher)
                            .font(NuriTheme.font(13)).foregroundColor(NuriTheme.secondary)
                        Text(verbatim: source.title)
                            .font(NuriTheme.font(15, bold: true)).foregroundColor(NuriTheme.ink)
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Label(language.copy("Read source", "查看原文", "查看原文"), systemImage: "arrow.up.right")
                        .font(NuriTheme.font(13, bold: true))
                        .fixedSize()
                        .foregroundColor(NuriTheme.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("push-local-source")
        }
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(NuriTheme.accent.opacity(0.16))
                Text("0\(index + 1)").font(NuriTheme.font(12, bold: true))
            }.frame(width: 28, height: 28)
            Text(text).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
            if !pick.isAudio {
                Spacer(minLength: 0)
                Image(systemName: completed.contains(index) ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(completed.contains(index) ? NuriTheme.accent : NuriTheme.secondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var filmPlayer: some View {
        let lines = pick.lines(language)
        return VStack(spacing: 16) {
            TimelineView(.animation(minimumInterval: 1.0/30, paused: started == nil)) { _ in
                let time = position
                let round = min(2, Int(time/7))
                let segment = time - Double(round)*7
                let prompt = pick == .film ? (segment < 2.5 ? 0 : (segment < 5 ? 1 : round + 2)) : round
                VStack(spacing: 16) {
                    PushLocalCover(pick: pick, time: time).aspectRatio(5.0/3.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                    ProgressView(value: time, total: duration).tint(NuriTheme.accent)
                    Text(lines[prompt]).font(NuriTheme.font(18, bold: true)).multilineTextAlignment(.center)
                }
            }
            control(started != nil, elapsed >= duration, audio: false) {
                if started != nil { stop() }
                else {
                    if elapsed >= duration { elapsed = 0 }
                    started = ProcessInfo.processInfo.systemUptime
                }
            }
        }.task(id: started) {
            guard let origin = started else { return }
            do { try await Task.sleep(nanoseconds: UInt64((duration-position)*1_000_000_000)) }
            catch { return }
            if started == origin { elapsed = duration; started = nil }
        }
    }

    private func control(_ active: Bool, _ complete: Bool, audio: Bool, action: @escaping () -> Void) -> some View {
        let halt = audio ? language.copy("Stop", "停止", "停止") : language.copy("Pause", "暂停", "暫停")
        let startLabel = audio && !pick.isAudio ? language.copy("Listen", "听全文", "聽全文") : language.copy("Play", "播放", "播放")
        let play = complete ? language.copy("Play again", "再播一次", "再播一次") : startLabel
        let symbol = active ? (audio ? "stop.fill" : "pause.fill") : (complete ? "arrow.clockwise" : "play.fill")
        return Button(action: action) {
            Label(active ? halt : play, systemImage: symbol).font(NuriTheme.font(16, bold: true))
                .frame(maxWidth: .infinity, minHeight: 48).foregroundColor(.white)
                .background(NuriTheme.accent, in: Capsule())
        }.buttonStyle(.plain).accessibilityIdentifier("push-local-play")
    }
}
