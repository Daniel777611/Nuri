import SwiftUI
import UIKit
import PhotosUI
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import NaturalLanguage

struct AlphaFriendCopy {
    let language: String

    static func traditional(_ chinese: String) -> String {
        chinese.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? chinese
    }

    var serverLanguage: String {
        let code = language.replacingOccurrences(of: "_", with: "-").lowercased()
        if code == "zh-tw" || code == "zh-hk" || code.hasPrefix("zh-hant") { return "zh-TW" }
        return code.hasPrefix("zh") ? "zh-CN" : "en"
    }

    func callAsFunction(_ chinese: String, _ english: String) -> String {
        switch serverLanguage {
        case "zh-TW": return Self.traditional(chinese)
        case "zh-CN": return chinese
        default: return english
        }
    }
}

private enum AlphaFriendStyle {
    static let ink = Color(red: 74 / 255, green: 69 / 255, blue: 77 / 255)
    static let secondary = Color(red: 112 / 255, green: 106 / 255, blue: 116 / 255)
    static let accent = Color(red: 115 / 255, green: 92 / 255, blue: 132 / 255)
    static let selected = Color(red: 193 / 255, green: 160 / 255, blue: 221 / 255)
    static let coral = Color(red: 235 / 255, green: 129 / 255, blue: 131 / 255)
    static let cream = Color(red: 1, green: 250 / 255, blue: 242 / 255)
}

private enum AlphaFriendIntent: String, CaseIterable {
    case ideas = "share_parenting_ideas"
    case talk = "talk_parenting"
    case similar = "similar_experiences"
    case outings = "outings_with_children"
    case nearby = "nearby_parents"
    case casual = "casual_chat"

    func label(_ copy: AlphaFriendCopy, short: Bool = false) -> String {
        switch self {
        case .ideas: return copy("交流育儿智慧", "Share parenting ideas")
        case .talk: return copy("聊聊育儿心事", "Talk about parenting")
        case .similar: return copy("与我经历相似", short ? "Similar experiences" : "Meet someone with similar experiences")
        case .outings: return copy("和我一起遛娃", short ? "Outings with children" : "Enjoy outings with children")
        case .nearby: return copy("在我附近", short ? "Nearby parents" : "Meet nearby parents")
        case .casual: return copy("随便聊聊", "Have a chat")
        }
    }
}

struct AlphaFriendsButton: View {
    let label: String
    let secondary: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ label: String, secondary: Bool = false, action: @escaping () -> Void) {
        self.label = label
        self.secondary = secondary
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 16))
                .multilineTextAlignment(.center)
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
                .frame(maxWidth: 212, minHeight: 50)
                .foregroundStyle(secondary ? AlphaFriendStyle.ink : Color.white)
                .background(secondary ? AlphaFriendStyle.cream.opacity(0.75) : AlphaFriendStyle.coral, in: Capsule())
                .opacity(enabled ? 1 : 0.4)
                .shadow(color: Color(red: 62 / 255, green: 37 / 255, blue: 34 / 255).opacity(0.10),
                        radius: 4, y: 2)
        }
        .buttonStyle(.plain)
    }
}

private struct AlphaFriendPage<Item: Decodable & Sendable>: Decodable, Sendable {
    let items: [Item]
    let nextCursor: String?
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }
}

private struct AlphaFriendParent: Decodable, Sendable {
    struct Avatar: Decodable, Sendable {
        let generatedURL: String?
        enum CodingKeys: String, CodingKey { case generatedURL = "generated_url" }
    }

    let id: String?
    let displayName: String
    let about: String
    let city: String
    let intents: [String]
    let avatar: Avatar?
    let anonymous: Bool?
    let virtual: Bool?
    let version: Int?

    enum CodingKeys: String, CodingKey {
        case id = "parent_id"
        case displayName = "display_name"
        case about, city, intents, avatar, anonymous, version
        case virtual = "is_virtual_parent"
    }

    var visibleID: String? { anonymous == true ? nil : id?.nonempty }
    var isVirtual: Bool { visibleID != nil && virtual == true }

    func name(_ copy: AlphaFriendCopy) -> String {
        visibleID == nil ? copy("匿名家长", "Anonymous parent") : (displayName.nonempty ?? copy("家长", "Parent"))
    }

    var generatedAvatar: URL? {
        guard isVirtual, let path = avatar?.generatedURL,
              path.range(of: #"^/api/community/v1/generated-avatars/[0-9]{8}/[a-z][a-z0-9-]{1,47}\.jpg$"#,
                         options: .regularExpression) != nil,
              let origin = AlphaAPI.baseURL.host else { return nil }
        return URL(string: "https://\(origin)\(path)")
    }
}

private struct AlphaFriendRelation: Decodable, Sendable {
    enum State: String, Decodable, Sendable {
        case none
        case sent = "invitation_sent"
        case received = "invitation_received"
        case connected, disconnected
        case blocked = "blocked_by_me"
    }

    let state: State
    let relationshipID: String?
    let invitationID: String?
    let conversationID: String?
    let allowedActions: [String]

    enum CodingKeys: String, CodingKey {
        case state
        case relationshipID = "relationship_id"
        case invitationID = "invitation_id"
        case conversationID = "conversation_id"
        case allowedActions = "allowed_actions"
    }
}

private struct AlphaFriendProfile: Decodable, Sendable {
    let exists: Bool
    let profile: AlphaFriendParent?
}

private struct AlphaFriendParentDetails: Decodable, Sendable {
    let parent: AlphaFriendParent
    let relationship: AlphaFriendRelation
}

private struct AlphaFriendRecommendation: Decodable, Identifiable, Sendable {
    let parent: AlphaFriendParent
    let distance: Double?
    let sharedIntents: [String]

    var id: String { parent.id ?? "" }

    enum CodingKeys: String, CodingKey {
        case parent
        case distance = "distance_miles"
        case sharedIntents = "shared_intents"
    }
}

private struct AlphaFriendInvite: Decodable, Identifiable, Sendable {
    let id: String
    let parent: AlphaFriendParent?

    enum CodingKeys: String, CodingKey {
        case parent
        case id = "invitation_id"
    }
}

private struct AlphaFriendInviteResult: Decodable, Sendable {
    let invitation: AlphaFriendInvite?
    let relationship: AlphaFriendRelation
}

private struct AlphaFriendContact: Decodable, Identifiable, Sendable {
    let id: String
    let parent: AlphaFriendParent
    let conversationID: String?

    enum CodingKeys: String, CodingKey {
        case parent
        case id = "relationship_id"
        case conversationID = "conversation_id"
    }
}

private struct AlphaFriendInbox: Decodable, Sendable {
    struct Item: Decodable, Identifiable, Sendable {
        struct Last: Decodable, Sendable { let preview: String? }
        let id: String
        let parent: AlphaFriendParent?
        let unreadCount: Int
        let lastMessage: Last?

        enum CodingKeys: String, CodingKey {
            case parent
            case id = "conversation_id"
            case unreadCount = "unread_count"
            case lastMessage = "last_message"
        }
    }
    struct Summary: Decodable, Sendable {
        let pendingInvitations: Int
        enum CodingKeys: String, CodingKey { case pendingInvitations = "pending_invitations" }
    }
    let items: [Item]
    let nextCursor: String?
    let hasMore: Bool
    let summary: Summary

    enum CodingKeys: String, CodingKey {
        case items, summary
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }
}

private struct AlphaFriendConversation: Decodable, Sendable {
    let id: String
    let parent: AlphaFriendParent?
    let allowedActions: [String]
    let messageMediaLimit: Int?

    enum CodingKeys: String, CodingKey {
        case parent
        case id = "conversation_id"
        case allowedActions = "allowed_actions"
        case messageMediaLimit = "message_media_limit"
    }
}

private struct AlphaFriendMessage: Decodable, Identifiable, Sendable {
    struct Media: Decodable, Identifiable, Sendable {
        let id: String
        enum CodingKeys: String, CodingKey { case id = "media_id" }
    }

    let id: String
    let conversationID: String
    let seq: Int
    let sender: String
    let text: String
    let language: String?
    let media: [Media]

    enum CodingKeys: String, CodingKey {
        case seq, sender, text, language, media
        case id = "message_id"
        case conversationID = "conversation_id"
    }
}

private struct AlphaFriendMessages: Decodable, Sendable {
    let conversation: AlphaFriendConversation
    let items: [AlphaFriendMessage]
    let nextCursor: String?
    let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case conversation, items
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }
}

private enum AlphaFriendAIPurpose: String, Sendable {
    case notes = "conversation_notes"
    case translation
}

private struct AlphaFriendAIParticipation: Decodable, Sendable {
    struct Request: Decodable, Sendable {
        let id: String
        let conversationID: String
        let state: String
        let initiatedBy: String
        let myDecision: String
        let parentDecision: String
        let version: Int
        let purpose: String
        let epoch: Int
        let noticeVersion: String
        let effective: Bool
        let effectiveFromSeq: Int?
        enum CodingKeys: String, CodingKey {
            case state, version, purpose, epoch, effective
            case conversationID = "conversation_id"
            case noticeVersion = "notice_version"
            case id = "request_id"
            case initiatedBy = "initiated_by"
            case myDecision = "my_decision"
            case parentDecision = "parent_decision"
            case effectiveFromSeq = "effective_from_seq"
        }
    }

    struct Requests: Decodable, Sendable {
        let notes: Request?
        let translation: Request?
        enum CodingKeys: String, CodingKey { case translation; case notes = "conversation_notes" }
    }

    struct Purposes: Decodable, Sendable {
        struct Translation: Decodable, Sendable {
            let botHistoryAllowed: Bool?
            enum CodingKeys: String, CodingKey { case botHistoryAllowed = "bot_history_allowed" }
        }
        let translation: Translation?
    }

    let conversationID: String
    let effective: Bool
    let epoch: Int
    let noticeVersion: String
    let notesOfferEligible: Bool?
    let requests: Requests
    let purposes: Purposes?

    enum CodingKeys: String, CodingKey {
        case requests, purposes, effective, epoch
        case conversationID = "conversation_id"
        case noticeVersion = "notice_version"
        case notesOfferEligible = "notes_offer_eligible"
    }

    func request(_ purpose: AlphaFriendAIPurpose) -> Request? {
        switch purpose {
        case .notes: return requests.notes
        case .translation: return requests.translation
        }
    }

    func matches(_ request: Request, purpose: AlphaFriendAIPurpose) -> Bool {
        request.conversationID == conversationID && request.purpose == purpose.rawValue
            && request.epoch == epoch && request.noticeVersion == noticeVersion && UUID(uuidString: request.id) != nil
    }
}

private struct AlphaFriendWrite: Encodable {
    var target_parent_id: String? = nil
    var client_request_id: String? = nil
    var client_message_id: String? = nil
    var decision: String? = nil
    var text: String? = nil
    var media_ids: [String]? = nil
    var last_read_seq: Int? = nil
    var intents: [String]? = nil
    var expected_version: Int? = nil
    var target_kind: String? = nil
    var target_id: String? = nil
    var reason: String? = nil
    var note: String? = nil
    var block: Bool? = nil
    var notice_version: String? = nil
    var purpose: String? = nil
    var data_uri: String? = nil
    var audio_base64: String? = nil
    var locale: String? = nil
    var ai_consent_version: String? = nil
    var target_language: String? = nil
    var confirmed: Bool? = nil
    var language: String? = nil
    var auto_translate_messages: Bool? = nil
}

private struct AlphaFriendEmpty: Decodable, Sendable {}
private struct AlphaFriendConversationWrite: Decodable, Sendable { let conversation: AlphaFriendConversation }
private struct AlphaFriendMessageWrite: Decodable, Sendable { let message: AlphaFriendMessage }
private struct AlphaFriendMediaWrite: Decodable, Sendable { let media: AlphaFriendMessage.Media }

@MainActor
struct AlphaFriendsService {
    let token: String
    let accountID: String?
    let onUnauthorized: () -> Void
    private let api = AlphaAPI()

    init(token: String, accountID: String? = nil, onUnauthorized: @escaping () -> Void) {
        self.token = token
        self.accountID = accountID
        self.onUnauthorized = onUnauthorized
    }

    fileprivate func get<Value: Decodable & Sendable>(_ endpoint: String, _ query: [String: String] = [:]) async throws -> Value {
        do {
            return try await api.get(route(endpoint, query), token: token)
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
            throw AlphaAPIError.unauthorized
        }
    }

    fileprivate func send<Value: Decodable & Sendable>(_ endpoint: String, method: String = "POST",
                                            timeout: TimeInterval = 30, body: AlphaFriendWrite) async throws -> Value {
        do {
            return try await api.send(route(endpoint, [:]), method: method, token: token, timeout: timeout, body: body)
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
            throw AlphaAPIError.unauthorized
        }
    }

    fileprivate func delete(_ endpoint: String, query: [String: String]) async throws {
        do {
            try await api.delete(route(endpoint, query), token: token)
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { onUnauthorized() }
            throw AlphaAPIError.unauthorized
        }
    }

    fileprivate func pathID(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw AlphaAPIError.invalidResponse }
        return id
    }

    private func route(_ endpoint: String, _ query: [String: String]) throws -> String {
        guard endpoint.hasPrefix("/") else { throw AlphaAPIError.invalidRequest }
        var components = URLComponents()
        components.path = "/community/v1" + endpoint
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            // The query middleware uses '+' as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let route = components.string else { throw AlphaAPIError.invalidRequest }
        return route
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}

private struct AlphaFriendPageStyle: ViewModifier {
    var name: String
    var beach = true

    func body(content: Content) -> some View {
        content
            .foregroundStyle(AlphaFriendStyle.ink)
            .background {
                GeometryReader { geometry in
                    Image(beach ? "AlphaCommunityBeach" : "AlphaCommunityHub")
                        .resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)
            }
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarHidden(false)
    }
}

private struct AlphaFriendFeedback: View {
    let loading: Bool
    let error: String?
    let retry: () -> Void
    let copy: AlphaFriendCopy

    var body: some View {
        if loading || error != nil {
            VStack(spacing: 12) {
                if let error {
                    Text(error).font(.system(size: 14)).multilineTextAlignment(.center)
                        .foregroundStyle(AlphaFriendStyle.secondary)
                    AlphaFriendsButton(copy("重试", "Retry"), secondary: true, action: retry)
                } else {
                    ProgressView().tint(AlphaFriendStyle.accent)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }
}

private struct AlphaFriendAvatar: View {
    let parent: AlphaFriendParent?
    let size: CGFloat
    var suggestion = false

    var body: some View {
        AsyncImage(url: parent?.generatedAvatar) { phase in
            if let photograph = phase.image {
                photograph.resizable().scaledToFill()
            } else if suggestion {
                ZStack(alignment: .topLeading) {
                    AlphaFriendStyle.coral.opacity(0.18)
                    Image("AlphaCommunitySuggestionHead").resizable()
                        .frame(width: 88.667, height: 77.467).offset(x: 11.2, y: 34.93)
                }
            } else {
                ZStack(alignment: .topLeading) {
                    Image(size == 104 ? "AlphaCommunityProfileBackground" : size == 32 ?
                          "AlphaCommunityFriendHeaderAvatarBackground" : "AlphaCommunityFriendAvatarBackground")
                        .resizable().scaledToFill()
                    Image(size == 104 ? "AlphaCommunityProfileHead" : size == 32 ?
                          "AlphaCommunityFriendHeaderAvatar" : "AlphaCommunityFriendAvatar")
                        .resizable().frame(width: size * 0.7917, height: size * 0.6917)
                        .offset(x: size * 0.1, y: size * 0.308)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: suggestion ? 16 : size / 2))
        .accessibilityHidden(true)
    }
}

private struct AlphaFriendBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count.formatted(.number.grouping(.never)))
                .font(.system(size: 8, weight: .semibold))
                .padding(.horizontal, 3)
                .frame(minWidth: 14, minHeight: 14)
                .background(AlphaFriendStyle.coral, in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

private struct AlphaFriendRow: View {
    let parent: AlphaFriendParent?
    let description: String
    var status: String? = nil
    var unread = 0
    let copy: AlphaFriendCopy

    var body: some View {
        HStack(spacing: 16) {
            AlphaFriendAvatar(parent: parent, size: 40)
                .overlay(alignment: .topTrailing) { AlphaFriendBadge(count: unread).offset(x: 3, y: -2) }
            VStack(alignment: .leading, spacing: 4) {
                let name = parent?.name(copy) ?? copy("匿名家长", "Anonymous parent")
                Text(parent?.isVirtual == true ? name + " · " + copy("AI 家长", "AI parent") : name)
                    .font(.system(size: 16)).lineLimit(1)
                Text(description).font(.system(size: 14)).foregroundStyle(AlphaFriendStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if let status {
                Text(status).font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.accent)
                .frame(width: 16)
                .accessibilityHidden(true)
        }
        .padding(8)
        .frame(minHeight: 72)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct AlphaFriendsCard: View {
    let service: AlphaFriendsService
    let language: String
    let accountID: String?
    let accountName: String
    let aiAllowed: () -> Bool
    let top: CGFloat
    @State private var expanded = false
    @State private var search = ""
    @State private var items: [AlphaFriendInbox.Item] = []
    @State private var pendingInvitations = 0
    @State private var loaded = false
    @State private var loading = false
    @State private var error: String?
    @State private var cursor: String?
    @State private var cursors: Set<String> = []
    @State private var revision = UUID()

    private var copy: AlphaFriendCopy { .init(language: language) }
    private var visibleItems: [AlphaFriendInbox.Item] {
        expanded ? items.filter {
            search.isEmpty || $0.parent?.name(copy).localizedCaseInsensitiveContains(search) == true
        } : Array(items.prefix(2))
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 12) {
                if expanded {
                    TextField(copy("搜索", "Search"), text: $search)
                        .font(.system(size: 14)).padding(12)
                        .background(.white.opacity(0.7), in: Capsule())
                        .accessibilityIdentifier("alpha0-community-inbox-search")
                } else {
                    introduction
                    NavigationLink {
                        AlphaFriendDiscovery(service: service, copy: copy, accountID: accountID,
                                             accountName: accountName, aiAllowed: aiAllowed)
                    } label: {
                        Text(copy("寻找育儿好友", "Find friends"))
                            .font(.system(size: 16))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(maxWidth: 212, minHeight: 50)
                            .foregroundStyle(.white)
                            .background(AlphaFriendStyle.coral, in: Capsule())
                            .shadow(color: AlphaFriendStyle.ink.opacity(0.10), radius: 4, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("alpha0-community-find-friends")
                }
                messages
            }
            .padding(.horizontal, 24)
            .padding(.top, expanded ? 24 : top)
            .padding(.bottom, expanded ? 24 : 16)
        }
        .modifier(AlphaCommunityHubCard())
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .accessibilityIdentifier("alpha0-community-friends-card")
        .task(id: expanded) { await load(reset: true) }
        .refreshable { await load(reset: true) }
        .onAppear {
            if loaded {
                Task { await load(reset: true) }
            }
        }
    }

    private var introduction: some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let width = geometry.size.width * 0.6102
                let height = width * 169.0034 / 200.1356
                Image("AlphaCommunityFriends").resizable()
                    .frame(width: width, height: height * 1.1066)
                    .frame(width: width, height: height, alignment: .top)
                    .clipped()
                    .offset(x: geometry.size.width * 0.2203, y: -5)
            }
            .frame(height: 180)
            .accessibilityHidden(true)
            Text(copy("认识聊得来的家长", "Meet other parents"))
                .font(.system(size: 18)).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 240, alignment: .top)
    }

    private var messages: some View {
        VStack(spacing: 4) {
            Rectangle().fill(.white.opacity(0.65)).frame(height: 1)
            HStack {
                Button {
                    withAnimation { expanded.toggle() }
                    if !expanded { search = "" }
                } label: {
                    HStack(spacing: 4) {
                        Text(copy("我的消息", "Messages")).font(.system(size: 16))
                        Image(systemName: expanded ? "chevron.down" : "chevron.up")
                            .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.accent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? copy("收起我的消息", "Collapse messages") : copy("展开我的消息", "Expand messages"))
                .accessibilityIdentifier("alpha0-community-inbox-toggle")
                NavigationLink {
                    AlphaFriendContacts(service: service, copy: copy, pending: pendingInvitations, aiAllowed: aiAllowed)
                } label: {
                    Image("AlphaCommunityAddressBook").resizable().scaledToFit()
                        .frame(width: 24, height: 24).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copy("通讯录", "Address book"))
                .accessibilityIdentifier("alpha0-community-address-book")
            }
            AlphaFriendFeedback(loading: loading && !loaded, error: error,
                                retry: { Task { await load(reset: !loaded || !expanded) } }, copy: copy)
            ForEach(visibleItems) { item in
                if let parent = item.parent, let parentID = parent.visibleID {
                    NavigationLink {
                        AlphaFriendChat(service: service, copy: copy, parentID: parentID, name: parent.name(copy),
                                        initialConversationID: item.id, aiAllowed: aiAllowed)
                    } label: {
                        AlphaFriendRow(parent: parent,
                                       description: item.lastMessage?.preview?.nonempty ?? copy("开始聊天吧", "Say hello"),
                                       unread: item.unreadCount, copy: copy)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("alpha0-community-conversation-\(item.id)")
                    Rectangle().fill(.white.opacity(0.65)).frame(height: 1)
                }
            }
            if loaded && items.isEmpty && error == nil {
                Text(expanded ? copy("还没有消息", "No messages yet")
                     : copy("建立联系后，消息会出现在这里", "Messages appear here once you connect"))
                    .font(.system(size: 14)).foregroundStyle(AlphaFriendStyle.secondary)
                    .multilineTextAlignment(.center).padding(.vertical, 12)
            }
            if expanded && cursor != nil {
                AlphaFriendsButton(copy("加载更多会话", "Load more conversations"), secondary: true) {
                    Task { await load(reset: false) }
                }
                .disabled(loading)
            }
        }
        .padding(.top, 4)
    }

    private func load(reset: Bool) async {
        if !reset, loading { return }
        let requestID = UUID()
        revision = requestID
        let requestingExpanded = expanded
        let requested = reset ? nil : cursor
        if let requested, cursors.contains(requested) { return }
        loading = true
        error = nil
        defer { if revision == requestID { loading = false } }
        do {
            var query = ["page_size": requestingExpanded ? "50" : "2"]
            if !requestingExpanded { query["preview_summary"] = "true" }
            if let requested { query["cursor"] = requested }
            let data: AlphaFriendInbox = try await service.get("/me/inbox", query)
            guard !Task.isCancelled, revision == requestID, expanded == requestingExpanded else { return }
            if reset { cursors.removeAll() }
            if let requested { cursors.insert(requested) }
            var known = Set(reset ? [] : items.map(\.id))
            let next = data.items.filter { known.insert($0.id).inserted }
            items = reset ? next : items + next
            cursor = data.hasMore && requestingExpanded ? data.nextCursor : nil
            if let cursor, cursors.contains(cursor) { self.cursor = nil }
            pendingInvitations = data.summary.pendingInvitations
            loaded = true
        } catch is CancellationError {
            return
        } catch {
            if revision == requestID { self.error = error.localizedDescription }
        }
    }
}

@MainActor
private struct AlphaFriendDiscovery: View {
    private enum Step { case loading, intent, profile, suggestions }
    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let accountID: String?
    let accountName: String
    let aiAllowed: () -> Bool
    @State private var step = Step.loading
    @State private var profile: AlphaFriendProfile?
    @State private var selection: Set<AlphaFriendIntent> = []
    @State private var initialIntents: [String]?
    @State private var availableAccountID: String?
    @State private var role = "any"
    @State private var distance = 0
    @State private var suggestions: [AlphaFriendRecommendation] = []
    @State private var error: String?
    @State private var loading = false
    @State private var saving = false
    @State private var revision = UUID()

    private var filters: String { "\(role):\(distance)" }
    private var title: String {
        switch step {
        case .loading: return copy("寻找育儿好友", "Find friends")
        case .intent: return copy("建立联系", "Make connections")
        case .profile: return copy("我的档案", "My profile")
        case .suggestions: return copy("推荐家长", "Suggested parents")
        }
    }

    var body: some View {
        Group {
            if step == .profile, let owner = availableAccountID {
                AlphaOwnCommunityProfile(token: service.token, language: copy.serverLanguage,
                                         owner: owner, onUnauthorized: service.onUnauthorized,
                                         initialIntents: initialIntents, onContinue: {
                    initialIntents = nil
                    showSuggestions()
                }).id(owner)
            } else if step == .suggestions {
                suggestionsPage.modifier(AlphaFriendPageStyle(name: title))
            } else {
                VStack(spacing: 16) {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 16) {
                            if step == .intent { intentOptions }
                            AlphaFriendFeedback(loading: loading, error: error, retry: {
                                Task { step == .intent ? await finishIntent(skip: false) : await loadProfile() }
                            }, copy: copy)
                        }
                        .padding(.horizontal, 24).padding(.vertical, 32)
                    }
                    .modifier(AlphaCommunityHubCard())
                    if step == .intent {
                        AlphaFriendsButton(copy("下一步", "Next")) {
                            Task { await finishIntent(skip: false) }
                        }
                        .disabled(loading || saving)
                        .accessibilityIdentifier("alpha0-community-intent-next")
                    }
                }
                .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 26)
                .modifier(AlphaFriendPageStyle(name: title))
            }
        }
        .task {
            if step == .loading { await loadProfile() }
        }
    }

    private var intentOptions: some View {
        VStack(spacing: 16) {
            HStack {
                Spacer()
                Button(copy("跳过", "Skip")) { Task { await finishIntent(skip: true) } }
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AlphaFriendStyle.secondary)
                    .frame(minWidth: 44, minHeight: 24)
                    .disabled(loading || saving)
            }
            Text(copy("你希望和新朋友一起", "With new friends, you'd like to…"))
                .font(.system(size: 16, weight: .medium)).multilineTextAlignment(.center)
                .frame(minHeight: 60, alignment: .top)
            ForEach(AlphaFriendIntent.allCases, id: \.self) { key in
                let active = selection.contains(key)
                Button {
                    if active { selection.remove(key) } else { selection.insert(key) }
                } label: {
                    Text(key.label(copy)).font(.system(size: 14)).multilineTextAlignment(.center)
                        .padding(.vertical, 10).padding(.horizontal, 12)
                        .frame(maxWidth: 248, minHeight: 44)
                        .foregroundStyle(active ? Color.white : AlphaFriendStyle.ink)
                        .background(active ? AlphaFriendStyle.selected : AlphaFriendStyle.cream.opacity(0.75), in: Capsule())
                        .shadow(color: .black.opacity(0.20), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("alpha0-community-intent-\(key.rawValue)")
            }
            Text(copy("多选", "Choose any that fit")).font(.system(size: 12, weight: .medium))
                .foregroundStyle(AlphaFriendStyle.secondary)
        }
    }

    private var suggestionsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 8) {
                Menu {
                    Picker(copy("类别", "Category"), selection: $role) {
                        Text(copy("不限", "Any")).tag("any")
                        Text(copy("妈妈", "Moms")).tag("mom")
                        Text(copy("爸爸", "Dads")).tag("dad")
                    }
                } label: {
                    let label = role == "mom" ? copy("妈妈", "Moms") : role == "dad" ? copy("爸爸", "Dads") : copy("不限", "Any")
                    filterPill(copy("类别", "Category") + "  " + label)
                }.accessibilityIdentifier("alpha0-community-filter-category")
                Menu {
                    Picker(copy("距离", "Distance"), selection: $distance) {
                        Text(copy("不限", "Any")).tag(0)
                        ForEach([1, 3, 5, 10], id: \.self) { value in
                            Text(copy("\(value) 英里", "\(value) mi")).tag(value)
                        }
                    }
                } label: {
                    filterPill(copy("距离", "Distance") + "  " + (distance == 0 ? copy("不限", "Any") :
                                                                copy("\(distance) 英里", "\(distance) mi")))
                }.accessibilityIdentifier("alpha0-community-filter-distance")
            }
            .padding(.horizontal, 12)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    AlphaFriendFeedback(loading: loading, error: error,
                                        retry: { Task { await loadSuggestions() } }, copy: copy)
                    ForEach(suggestions) { item in
                        if let parentID = item.parent.visibleID {
                            NavigationLink {
                                AlphaFriendParentPage(service: service, copy: copy, parentID: parentID, aiAllowed: aiAllowed)
                            } label: { suggestionRow(item) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("alpha0-community-suggestion-\(parentID)")
                        }
                    }
                    if !loading && error == nil && suggestions.isEmpty {
                        Text(copy("暂时没有合适的家长", "No matching parents yet"))
                            .font(.system(size: 16)).foregroundStyle(AlphaFriendStyle.secondary)
                        AlphaFriendsButton(copy("修改我的档案", "Edit my profile"), secondary: true) { step = .profile }
                    }
                }
                .padding(12)
            }
            .modifier(AlphaCommunityHubCard())
        }
        .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 40)
        .task(id: filters) { await loadSuggestions() }
    }

    private func filterPill(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.down").font(.system(size: 10)).accessibilityHidden(true)
        }
        .foregroundStyle(AlphaFriendStyle.secondary)
        .padding(.horizontal, 12).frame(maxWidth: 144, minHeight: 32)
        .background(.white.opacity(0.5), in: Capsule())
    }

    private func suggestionRow(_ item: AlphaFriendRecommendation) -> some View {
        HStack(spacing: 16) {
            AlphaFriendAvatar(parent: item.parent, size: 112, suggestion: true)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(item.parent.name(copy) + (item.parent.isVirtual ? " · " + copy("AI 家长", "AI parent") : ""))
                        .font(.system(size: 18, weight: .medium))
                    Spacer(minLength: 0)
                    if let miles = item.distance {
                        let value = miles.formatted(.number.precision(.fractionLength(0...1)))
                        Text(copy("约 \(value) 英里", "About \(value) miles"))
                            .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary).lineLimit(1)
                    } else if !item.parent.city.isEmpty {
                        Text(item.parent.city).font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary).lineLimit(1)
                    }
                }
                Text(item.parent.about.nonempty ?? copy("还没有写介绍", "No introduction yet")).lineLimit(2)
                if !item.sharedIntents.isEmpty {
                    let names = item.sharedIntents.compactMap(AlphaFriendIntent.init(rawValue:)).map { $0.label(copy, short: true) }
                    if !names.isEmpty {
                        Text(copy("你们都想 · ", "You both want · ") + names.joined(separator: copy("、", ", ")))
                            .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 20))
        .contentShape(Rectangle())
    }

    private func loadProfile() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let value: AlphaFriendProfile = try await service.get("/profiles/me")
            let resolvedID: String
            if let accountID = accountID ?? availableAccountID {
                resolvedID = accountID
            } else {
                let account: AlphaUser = try await AlphaAPI().get("/auth/me", token: service.token)
                resolvedID = account.id
            }
            guard !Task.isCancelled else { return }
            availableAccountID = resolvedID
            profile = value
            selection = Set((value.profile?.intents ?? []).compactMap(AlphaFriendIntent.init(rawValue:)))
            let alreadyChose = !selection.isEmpty || UserDefaults.standard.bool(forKey: intentKey(resolvedID))
            if !alreadyChose { step = .intent }
            else if value.exists { showSuggestions() }
            else { step = .profile }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled { service.onUnauthorized() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func showSuggestions() {
        suggestions = []
        error = nil
        step = .suggestions
    }

    private func finishIntent(skip: Bool) async {
        guard let profile, let id = availableAccountID, !loading, !saving else { return }
        saving = true
        error = nil
        defer { saving = false }
        let selected = AlphaFriendIntent.allCases.filter(selection.contains).map(\.rawValue)
        do {
            if !skip, profile.exists {
                guard let version = profile.profile?.version, version > 0 else { throw AlphaAPIError.invalidResponse }
                let updated: AlphaFriendProfile = try await service.send("/profiles/me", method: "PATCH",
                                                                         body: .init(intents: selected, expected_version: version))
                guard !Task.isCancelled else { return }
                self.profile = updated
            } else if !skip {
                initialIntents = selected
            }
            UserDefaults.standard.set(true, forKey: intentKey(id))
            step = .profile
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func loadSuggestions() async {
        let requestID = UUID()
        revision = requestID
        loading = true
        error = nil
        suggestions = []
        defer { if revision == requestID { loading = false } }
        do {
            var filters = ["role": role]
            if distance != 0 { filters["distance_miles"] = String(distance) }
            let page: AlphaFriendPage<AlphaFriendRecommendation> = try await service.get("/recommendations", filters)
            guard revision == requestID, !Task.isCancelled else { return }
            var seen: Set<String> = []
            suggestions = page.items.filter { $0.parent.visibleID != nil && seen.insert($0.id).inserted }
        } catch {
            if revision == requestID && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func intentKey(_ accountID: String) -> String { "community.friend-intent-completed." + accountID }
}

private struct AlphaFriendProfileCard: View {
    let parent: AlphaFriendParent
    let copy: AlphaFriendCopy
    var own = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                AlphaFriendAvatar(parent: parent, size: 104)
                VStack(alignment: .leading, spacing: 4) {
                    Text(parent.name(copy)).font(.system(size: 36, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                    if parent.isVirtual {
                        Text(copy("AI 家长", "AI parent")).font(.system(size: 14)).foregroundStyle(AlphaFriendStyle.secondary)
                    }
                    if !parent.city.isEmpty {
                        Text(parent.city).font(.system(size: 14, weight: .medium)).foregroundStyle(AlphaFriendStyle.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            Rectangle().fill(AlphaFriendStyle.accent.opacity(0.22)).frame(height: 1)
            Text(own ? copy("关于我", "About me") : copy("关于对方", "About this parent"))
                .font(.system(size: 16, weight: .medium))
            Text(parent.about.nonempty ?? copy("还没有写介绍", "No introduction yet")).font(.system(size: 18))
            let intents = parent.intents.compactMap(AlphaFriendIntent.init(rawValue:))
            if !intents.isEmpty {
                Text(own ? copy("希望和新朋友一起", "With new friends, I'd like to…") : copy("对方希望", "They'd like to…"))
                    .font(.system(size: 16, weight: .medium))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 123), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(intents, id: \.self) { action in
                        Text(action.label(copy, short: true)).font(.system(size: 16)).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 36).padding(.horizontal, 8)
                            .foregroundStyle(.white)
                            .background(AlphaFriendStyle.selected, in: Capsule())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
private struct AlphaFriendContacts: View {
    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let pending: Int
    let aiAllowed: () -> Bool
    var invitations = false
    var onTargetShown: (() async -> Void)? = nil

    @State private var search = ""
    @State private var contacts: [AlphaFriendContact] = []
    @State private var received: [AlphaFriendInvite] = []
    @State private var sent: [AlphaFriendInvite] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var presentedTarget = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            TextField(copy("搜索", "Search"), text: $search)
                .font(.system(size: 14)).padding(.horizontal, 14).frame(minHeight: 32)
                .background(.white.opacity(0.7), in: Capsule())
                .padding(.horizontal, 24).padding(.top, 16).padding(.bottom, 8)
                .accessibilityIdentifier("alpha0-community-contacts-search")
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    if !invitations { invitationsLink }
                    AlphaFriendFeedback(loading: loading && !loaded, error: error,
                                        retry: { Task { await load() } }, copy: copy)
                    if invitations {
                        group(copy("收到的邀请", "Received invitations"), entries: received, incoming: true)
                        group(copy("发出的邀请", "Sent invitations"), entries: sent, incoming: false)
                        Text(copy("已建立联系", "Connected")).font(.system(size: 14, weight: .medium))
                    }
                    contactRows
                }
                .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 24)
            }
        }
        .modifier(AlphaCommunityHubCard())
        .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 22)
        .modifier(AlphaFriendPageStyle(name: invitations ? copy("新的联系", "New connections") : copy("通讯录", "Address book"), beach: false))
        .task { await load() }
        .refreshable { await load() }
    }

    private var invitationsLink: some View {
        NavigationLink {
            AlphaFriendContacts(service: service, copy: copy, pending: pending, aiAllowed: aiAllowed, invitations: true)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(copy("新的联系", "New connections")).font(.system(size: 16, weight: .medium))
                        AlphaFriendBadge(count: pending)
                    }
                    Text(copy("查看请求与回应", "View requests and responses"))
                        .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.accent)
            }
            .padding(4).frame(minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("alpha0-community-new-connections")
    }

    private func group(_ title: String, entries: [AlphaFriendInvite], incoming: Bool) -> some View {
        let results = entries.filter { matches($0.parent) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 14, weight: .medium))
                if loaded { Text(String(results.count)).font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary) }
            }
            .frame(minHeight: 24)
            ForEach(results) { entry in
                if let parent = entry.parent, let id = parent.visibleID {
                    NavigationLink {
                        AlphaFriendParentPage(service: service, copy: copy, parentID: id, aiAllowed: aiAllowed,
                                              onChanged: { Task { await load() } })
                    } label: {
                        AlphaFriendRow(parent: parent,
                                       description: incoming ? copy("邀请你建立联系", "Invited you to connect")
                                       : copy("邀请已发出", "Invitation sent"),
                                       status: incoming ? copy("待你通过", "Awaiting you") : copy("等待通过", "Pending"),
                                       unread: incoming ? 1 : 0, copy: copy)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("alpha0-community-invitation-\(entry.id)")
                    divider
                }
            }
        }
    }

    private var contactRows: some View {
        let sorted = contacts.filter { matches($0.parent) }.sorted {
            $0.parent.name(copy).localizedCompare($1.parent.name(copy)) == .orderedAscending
        }
        return Group {
            if !invitations { divider }
            ForEach(Array(sorted.enumerated()), id: \.element.id) { index, entry in
                let name = entry.parent.name(copy)
                if !invitations, let letter = name.first,
                   index == 0 || sorted[index - 1].parent.name(copy).first != letter {
                    Text(String(letter).uppercased()).font(.system(size: 10)).frame(minHeight: 24)
                }
                if let id = entry.parent.visibleID {
                    NavigationLink {
                        if invitations {
                            AlphaFriendParentPage(service: service, copy: copy, parentID: id, aiAllowed: aiAllowed)
                        } else {
                            AlphaFriendChat(service: service, copy: copy, parentID: id, name: name,
                                            initialConversationID: entry.conversationID, aiAllowed: aiAllowed)
                        }
                    } label: {
                        AlphaFriendRow(parent: entry.parent, description: invitations ? copy("已建立联系", "Connected") :
                                       (entry.parent.about.nonempty ?? copy("开始聊天", "Start chatting")),
                                       status: invitations ? copy("已建立联系", "Connected") : nil, copy: copy)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("alpha0-community-contact-\(entry.id)")
                    divider
                }
            }
            if !invitations && loaded && sorted.isEmpty {
                Text(copy("还没有联系人", "No contacts yet")).foregroundStyle(AlphaFriendStyle.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 16)
            }
        }
    }

    private var divider: some View { Rectangle().fill(.white.opacity(0.65)).frame(height: 1) }

    private func matches(_ parent: AlphaFriendParent?) -> Bool {
        guard let parent, parent.visibleID != nil else { return false }
        return search.isEmpty || parent.name(copy).localizedCaseInsensitiveContains(search)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            async let contactResult: AlphaFriendPage<AlphaFriendContact> = service.get("/me/contacts", ["page_size": "50"])
            if invitations {
                async let receivedResult: AlphaFriendPage<AlphaFriendInvite> = service.get(
                    "/invitations", ["page_size": "50", "direction": "received", "state": "pending"]
                )
                async let sentResult: AlphaFriendPage<AlphaFriendInvite> = service.get(
                    "/invitations", ["page_size": "50", "direction": "sent", "state": "pending"]
                )
                let (contacts, received, sent) = try await (contactResult, receivedResult, sentResult)
                guard !Task.isCancelled else { return }
                self.contacts = contacts.items
                self.received = received.items
                self.sent = sent.items
            } else {
                let page = try await contactResult
                guard !Task.isCancelled else { return }
                contacts = page.items
            }
            loaded = true
            if !presentedTarget, let onTargetShown {
                presentedTarget = true
                await onTargetShown()
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

@MainActor
private struct AlphaFriendParentPage: View {
    private enum Outcome: Equatable { case profile, invited, connected }
    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let parentID: String
    let aiAllowed: () -> Bool
    var onChanged: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var details: AlphaFriendParentDetails?
    @State private var outcome = Outcome.profile
    @State private var conversationID: String?
    @State private var chat = false
    @State private var reporting = false
    @State private var loading = false
    @State private var busy = false
    @State private var error: String?
    @State private var requestKeys: [String: String] = [:]

    private var name: String { details?.parent.name(copy) ?? copy("家长", "Parent") }

    var body: some View {
        VStack(spacing: 16) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    AlphaFriendFeedback(loading: loading, error: error,
                                        retry: { Task { await refresh() } }, copy: copy)
                    switch outcome {
                    case .profile:
                        if let details { profile(details) }
                    case .invited:
                        completion
                    case .connected:
                        completion
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 32)
            }
            .modifier(AlphaCommunityHubCard())
            if outcome == .invited {
                AlphaFriendsButton(copy("返回社区", "Back to community")) { dismiss() }
            } else if outcome == .connected {
                AlphaFriendsButton(copy("开始聊天", "Start chatting")) { chat = true }
                    .accessibilityIdentifier("alpha0-community-connected-chat")
            }
            NavigationLink(isActive: $chat) {
                AlphaFriendChat(service: service, copy: copy, parentID: parentID, name: name,
                                initialConversationID: conversationID, aiAllowed: aiAllowed)
            } label: {
                EmptyView()
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 12).padding(.top, 16).padding(.bottom, 26)
        .modifier(AlphaFriendPageStyle(name: copy("家长档案", "Parent profile")))
        .accessibilityIdentifier("alpha0-community-parent-profile")
        .task { await refresh() }
        .sheet(isPresented: $reporting) {
            AlphaFriendReport(service: service, copy: copy, kind: "parent", id: parentID, mayBlock: true) {
                Task { await refresh() }
                onChanged?()
            }
        }
    }

    private func profile(_ data: AlphaFriendParentDetails) -> some View {
        VStack(spacing: 16) {
            AlphaFriendProfileCard(parent: data.parent, copy: copy)
            AlphaFriendsButton(actionLabel(data.relationship.state)) { Task { await connect() } }
                .disabled(busy || data.relationship.state == .sent || data.relationship.state == .blocked)
                .accessibilityIdentifier("alpha0-community-parent-connect")
            AlphaFriendsButton(data.relationship.state == .received ? copy("拒绝", "Decline") : copy("稍后再说", "Maybe later"),
                               secondary: true) {
                if data.relationship.state == .received { Task { await decline() } }
                else { dismiss() }
            }
            .disabled(busy)
            Button(copy("举报这位家长", "Report this parent")) { reporting = true }
                .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary).frame(minHeight: 44)
        }
    }

    private var completion: some View {
        VStack(spacing: 12) {
            if outcome == .invited {
                Image("AlphaCommunityInviteSent").resizable().scaledToFit()
                    .frame(width: 179, height: 223)
                    .frame(maxHeight: 322, alignment: .top)
                    .padding(.top, 42)
                    .accessibilityHidden(true)
            } else {
                ZStack {
                    portrait(purple: false).offset(x: -50, y: -32)
                    portrait(purple: true).offset(x: 50, y: 33)
                }
                .frame(height: 228)
                .accessibilityHidden(true)
            }
            Text(outcome == .invited ? copy("你的邀请已发送", "Your invitation has been sent") :
                 copy("你和 \(name) 已建立联系", "You're now connected with \(name)"))
                .font(.system(size: 24, weight: .medium)).multilineTextAlignment(.center)
            Text(outcome == .invited ? copy("对方通过后，你们就可以开始聊天", "You can chat once they accept") :
                 copy("打个招呼，开始聊聊吧", "Say hello and start chatting"))
                .font(.system(size: 14)).foregroundStyle(AlphaFriendStyle.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: outcome == .invited ? 463 : 410)
    }

    private func portrait(purple: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            Image(purple ? "AlphaCommunityConnectedPurple" : "AlphaCommunityConnectedPink").resizable()
            Image("AlphaCommunityConnectedHead").resizable()
                .frame(width: 115.583, height: 100.983).offset(x: 14.6, y: 45.016)
        }
        .frame(width: 146, height: 146)
        .clipShape(Circle())
    }

    private func actionLabel(_ state: AlphaFriendRelation.State) -> String {
        switch state {
        case .connected: return copy("开始聊天", "Start chatting")
        case .received: return copy("通过邀请", "Accept")
        case .sent: return copy("等待对方通过", "Waiting for them")
        case .blocked: return copy("已屏蔽", "Blocked")
        case .none, .disconnected: return copy("建立联系", "Connect")
        }
    }

    private func refresh() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            let id = try service.pathID(parentID)
            let value: AlphaFriendParentDetails = try await service.get("/parents/\(id)")
            guard value.parent.visibleID == parentID else { throw AlphaAPIError.invalidResponse }
            if !Task.isCancelled { details = value }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func key(_ action: String) -> String {
        if let key = requestKeys[action] { return key }
        let key = UUID().uuidString.lowercased()
        requestKeys[action] = key
        return key
    }

    private func connect() async {
        guard !busy, let data = details, data.parent.visibleID == parentID else { return }
        let relation = data.relationship
        if relation.state == .connected {
            conversationID = relation.conversationID
            chat = true
            return
        }
        guard relation.state == .received || relation.state == .none || relation.state == .disconnected else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let response: AlphaFriendInviteResult
            if relation.state == .received {
                guard let current = relation.invitationID else { throw AlphaAPIError.invalidResponse }
                let id = try service.pathID(current)
                response = try await service.send("/invitations/\(id)/decisions",
                                                  body: .init(client_request_id: key("accept:\(id)"), decision: "accept"))
                guard response.invitation?.id == id, response.relationship.state == .connected else {
                    throw AlphaAPIError.invalidResponse
                }
            } else {
                response = try await service.send("/invitations", body: .init(target_parent_id: try service.pathID(parentID),
                                                                              client_request_id: key("invite:\(parentID)")))
            }
            if let confirmed = response.invitation?.parent?.visibleID, confirmed != parentID {
                throw AlphaAPIError.invalidResponse
            }
            guard !Task.isCancelled else { return }
            onChanged?()
            if response.relationship.state == .connected {
                conversationID = response.relationship.conversationID
                outcome = .connected
            } else if response.relationship.state == .sent {
                outcome = .invited
            } else { throw AlphaAPIError.invalidResponse }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func decline() async {
        guard !busy, details?.relationship.state == .received, let current = details?.relationship.invitationID else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let id = try service.pathID(current)
            let response: AlphaFriendInviteResult = try await service.send(
                "/invitations/\(id)/decisions",
                body: .init(client_request_id: key("decline:\(id)"), decision: "decline")
            )
            guard response.invitation?.id == id else { throw AlphaAPIError.invalidResponse }
            if !Task.isCancelled { onChanged?(); dismiss() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

@MainActor
struct AlphaFriendReport: View {
    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let kind: String
    let id: String
    let mayBlock: Bool
    let onSent: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reason = ""
    @State private var note = ""
    @State private var block = false
    @State private var submitting = false
    @State private var error: String?

    private var reasons: [(String, String)] {
        [("harassment", copy("骚扰", "Harassment")), ("sexual", copy("色情内容", "Sexual content")),
         ("hate", copy("仇恨言论", "Hate speech")), ("child_safety", copy("儿童安全", "Child safety")),
         ("self_harm", copy("自伤风险", "Self-harm")), ("spam", copy("垃圾信息", "Spam")), ("other", copy("其他", "Other"))]
    }

    var body: some View {
        NavigationView {
            Form {
                Picker(copy("举报原因", "Reason"), selection: $reason) {
                    Text(copy("请选择", "Select a reason")).tag("")
                    ForEach(reasons, id: \.0) { item in Text(item.1).tag(item.0) }
                }
                TextField(copy("补充说明（选填）", "More details (optional)"), text: $note)
                if mayBlock { Toggle(copy("同时屏蔽", "Also block"), isOn: $block) }
                if let error { Text(error).foregroundStyle(AlphaFriendStyle.coral) }
                Button(copy("提交举报", "Submit report")) { Task { await submit() } }
                    .disabled(reason.isEmpty || submitting)
            }
            .navigationTitle(copy("举报", "Report"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(copy("取消", "Cancel")) { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(submitting)
    }

    private func submit() async {
        guard !submitting, reasons.contains(where: { $0.0 == reason }) else { return }
        submitting = true
        error = nil
        defer { submitting = false }
        do {
            let _: AlphaFriendEmpty = try await service.send("/reports", body: .init(target_kind: kind,
                    target_id: try service.pathID(id), reason: reason, note: String(note.prefix(300)).nonempty, block: mayBlock && block))
            if !Task.isCancelled { onSent(); dismiss() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct AlphaFriendAIResponse: Decodable, Sendable { let request: AlphaFriendAIParticipation.Request }
private struct AlphaFriendPreferences: Decodable, Sendable {
    let autoTranslate: Bool
    let version: Int
    enum CodingKeys: String, CodingKey { case version; case autoTranslate = "auto_translate_messages" }
}
private struct AlphaFriendTranslation: Decodable, Sendable {
    struct Original: Decodable, Sendable { let text: String }
    struct Value: Decodable, Sendable {
        let text: String
        let kind: String
        let state: String
        let targetLanguage: String
        enum CodingKeys: String, CodingKey { case text, kind, state; case targetLanguage = "target_language" }
    }
    let original: Original
    let translation: Value
    let messageID: String
    enum CodingKeys: String, CodingKey { case original, translation; case messageID = "message_id" }
}

private struct AlphaFriendTranslationScope: Equatable {
    let conversationID: String
    let epoch: Int
    let requestID: String
    let noticeVersion: String
    let afterSeq: Int
    let language: String
    let allowsBotHistory: Bool

    init?(state: AlphaFriendAIParticipation, language: String, isVirtual: Bool) {
        guard state.epoch >= 0, !state.noticeVersion.isEmpty, let request = state.requests.translation,
              state.matches(request, purpose: .translation), request.state == "effective", request.effective,
              request.myDecision == "allow", request.parentDecision == "allow",
              let afterSeq = request.effectiveFromSeq, afterSeq >= 0 else { return nil }
        conversationID = state.conversationID
        epoch = state.epoch
        requestID = request.id
        noticeVersion = state.noticeVersion
        self.afterSeq = afterSeq
        self.language = language
        allowsBotHistory = isVirtual && state.purposes?.translation?.botHistoryAllowed == true
    }

    func covers(_ message: AlphaFriendMessage) -> Bool {
        message.sender == "parent" && message.conversationID == conversationID
            && (allowsBotHistory || message.seq > afterSeq)
    }
}

private enum AlphaFriendMessageLanguage {
    static func detected(_ text: String) -> String? {
        // Earlier builds omitted the language field, so English messages could
        // carry the server's zh-CN default. Prefer confident local detection.
        let sample = String(text.prefix(800))
        guard sample.unicodeScalars.filter(CharacterSet.letters.contains).count >= 8 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence >= 0.7, language.rawValue != "und" else { return nil }
        return language.rawValue
    }

    static func needsTranslation(_ message: AlphaFriendMessage, to target: String) -> Bool {
        guard message.text.nonempty != nil else { return false }
        // Some early AI parents have a zh-CN language tag even for Latin text.
        let letters = message.text.unicodeScalars.filter(CharacterSet.letters.contains)
        guard !letters.isEmpty else { return false }
        if target.hasPrefix("zh-"), letters.count >= 3,
           letters.allSatisfy({ $0.isASCII }) { return true }
        let source = (detected(message.text) ?? message.language ?? "").lowercased().replacingOccurrences(of: "_", with: "-")
        switch target {
        case "en": return source != "en" && !source.hasPrefix("en-")
        case "zh-CN": return !["zh-cn", "zh-sg", "zh-hans"].contains(source)
        case "zh-TW": return !["zh-tw", "zh-hk", "zh-mo", "zh-hant"].contains(source)
        default: return false
        }
    }
}
private struct AlphaFriendTranscription: Decodable, Sendable {
    let text: String
    enum CodingKeys: String, CodingKey { case text = "draft_text" }
}

@MainActor
private struct AlphaFriendChat: View {
    private struct ReportTarget: Identifiable { let id: String }
    private struct Consent: Identifiable {
        let id = UUID()
        let conversationID: String
        let epoch: Int
        let noticeVersion: String
        let purpose: AlphaFriendAIPurpose
        let request: AlphaFriendAIParticipation.Request?
        let offerKey: String?
    }
    private struct Photo: Identifiable {
        let id = UUID()
        let jpeg: Data
        var mediaID: String?
    }

    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let parentID: String
    let name: String
    let initialConversationID: String?
    let aiAllowed: () -> Bool
    var highlightedRequestID: String? = nil
    var onTargetShown: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var conversation: AlphaFriendConversation?
    @State private var messages: [AlphaFriendMessage] = []
    @State private var participation: AlphaFriendAIParticipation?
    @State private var autoTranslate = false
    @State private var preferenceVersion: Int?
    @State private var changingTranslationPreference = false
    @State private var askingTranslationPreference = false
    @State private var translations: [String: String] = [:]
    @State private var originals: Set<String> = []
    @State private var translationScope: AlphaFriendTranslationScope?
    @State private var translationPausedEpoch: Int?
    @State private var failedTranslations: Set<String> = []
    @State private var translationTask: Task<Void, Never>?
    @State private var translationWorkID: UUID?
    @State private var nextCursor: String?
    @State private var historicalCursors: Set<String> = []
    @State private var draft = ""
    @State private var photos: [Photo] = []
    @State private var presentingPhotos = false
    @State private var hasLoaded = false
    @State private var loading = false
    @State private var sending = false
    @State private var aiBusy = false
    @State private var presentedTarget = false
    @State private var error: String?
    @State private var receivedThrough = 0
    @State private var consent: Consent?
    @State private var consentError: String?
    @State private var presentedChoices: Set<String> = []
    @State private var reporting: ReportTarget?
    @State private var requestKeys: [String: String] = [:]
    @State private var recording: AVAudioRecorder?
    @State private var recordingURL: URL?
    @State private var transcribing = false
    @State private var active = false

    private var canSend: Bool { conversation?.allowedActions.contains("send_message") == true }
    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var photoLimit: Int { max(0, min(10, conversation?.messageMediaLimit ?? 9)) }
    private var conversationID: String? { conversation?.id ?? initialConversationID }
    private var currentTranslationScope: AlphaFriendTranslationScope? {
        guard autoTranslate, canSend, aiAllowed(), let state = participation,
              state.conversationID == conversation?.id, state.epoch != translationPausedEpoch else { return nil }
        return AlphaFriendTranslationScope(state: state, language: copy.serverLanguage,
                                           isVirtual: conversation?.parent?.isVirtual == true)
    }
    private var waitingForNotes: Bool {
        guard let request = participation?.requests.notes else { return false }
        return request.state == "pending" && request.myDecision == "allow"
    }
    private var isWaitingForTranslation: Bool {
        guard let request = participation?.requests.translation else { return false }
        return request.state == "pending" && request.myDecision == "allow"
    }
    private var canOfferTranslation: Bool {
        autoTranslate && aiAllowed() && hasCrossLanguageMessages
    }
    private var hasCrossLanguageMessages: Bool {
        messages.contains {
            $0.sender == "parent" && AlphaFriendMessageLanguage.needsTranslation($0, to: copy.serverLanguage)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if isWaitingForTranslation && autoTranslate {
                Text(copy("自动翻译等待对方同意", "Waiting for their translation consent"))
                    .font(.footnote)
                    .foregroundStyle(AlphaFriendStyle.secondary)
                    .padding(.vertical, 6)
            } else if conversation?.parent?.isVirtual == true, canSend, aiAllowed(), preferenceVersion != nil,
                      currentTranslationScope == nil, participation?.requests.translation == nil || !autoTranslate,
                      hasCrossLanguageMessages {
                Button(copy("开启自动翻译", "Turn on automatic translation")) {
                    if autoTranslate { openConsent(.translation) }
                    else { askingTranslationPreference = true }
                }
                .font(.footnote)
                .foregroundStyle(AlphaFriendStyle.accent)
                .frame(minHeight: 44)
                .buttonStyle(.plain)
                .disabled(aiBusy || participation == nil)
            }
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 20) {
                        if nextCursor != nil {
                            Button(copy("加载早期消息", "Load older messages")) { Task { await load(history: true) } }
                                .disabled(loading)
                        }
                        AlphaFriendFeedback(loading: loading && !hasLoaded, error: error,
                                            retry: { Task { await load() } }, copy: copy)
                        if hasLoaded && messages.isEmpty && error == nil {
                            Text(copy("打个招呼吧", "Say hello"))
                                .foregroundStyle(AlphaFriendStyle.secondary)
                        }
                        ForEach(messages) { message in messageRow(message).id(message.id) }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("alpha0-community-parent-chat")
                .onChange(of: messages.last?.id) { last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
                .refreshable { await load() }
            }
            composer
        }
        .foregroundStyle(AlphaFriendStyle.ink)
        .background(AlphaFriendStyle.cream.ignoresSafeArea())
        .navigationBarHidden(true)
        .accessibilityHidden(consent != nil)
        .overlay {
            if let consent { consentDialog(consent) }
        }
        .task {
            active = true
            await load()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 15_000_000_000) }
                catch { return }
                if scenePhase == .active, active, !sending, !aiBusy { await load(quietly: true) }
            }
        }
        .onAppear { active = true }
        .onDisappear {
            active = false
            stopTranslationWork()
            if !presentingPhotos { discardRecording() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background {
                stopTranslationWork()
                discardRecording()
            } else if phase == .active, active {
                Task { await load(quietly: hasLoaded) }
            }
        }
        .onChange(of: currentTranslationScope) { scope in
            updateTranslationScope(scope)
        }
        .sheet(isPresented: $presentingPhotos) {
            AlphaFriendPhotoPicker(available: max(1, photoLimit - photos.count)) { results in
                for jpeg in results.prefix(max(0, photoLimit - photos.count)) { photos.append(Photo(jpeg: jpeg)) }
            }
        }
        .sheet(item: $reporting) { item in
            AlphaFriendReport(service: service, copy: copy, kind: "message", id: item.id, mayBlock: true) {
                Task { await load() }
            }
        }
        .alert(copy("开启消息自动翻译？", "Turn on automatic translation?"), isPresented: $askingTranslationPreference) {
            Button(copy("开启", "Turn on")) { Task { await enableTranslationPreference() } }
            Button(copy("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(copy("开启后，Nuri 会自动翻译漂流瓶回复，以及已获对话翻译许可的家长消息。相关文字会发送给 AI 服务商翻译。",
                      "Nuri automatically translates bottle replies and parent messages with conversation translation consent. Relevant text goes to our AI provider for translation."))
        }
    }

    private func consentDialog(_ value: Consent) -> some View {
        ZStack {
            Color.black.opacity(0.30).ignoresSafeArea()
                .accessibilityHidden(true)
            GeometryReader { viewport in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .center, spacing: 14) {
                        Button {
                            closeConsent(value)
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 20))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .disabled(aiBusy)
                        .accessibilityLabel(copy("关闭", "Close"))
                        Text(value.purpose == .notes
                             ? copy("允许 Nuri 使用这段对话？", "Allow Nuri to use this conversation?")
                             : copy("允许 Nuri 自动翻译？", "Allow Nuri to translate messages?"))
                            .font(.title3.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        Text(consentDescription(value.purpose))
                            .font(.subheadline)
                            .foregroundStyle(AlphaFriendStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let consentError {
                            Text(consentError).font(.footnote).foregroundStyle(AlphaFriendStyle.coral)
                        }
                        AlphaFriendsButton(value.request == nil ? copy("同意并请求对方", "Agree and ask them") : copy("同意", "Agree")) {
                            Task { await respond(value, agree: true) }
                        }
                        .disabled(aiBusy)
                        .accessibilityIdentifier("alpha0-community-ai-consent-agree")
                        AlphaFriendsButton(value.request == nil ? copy("暂不开启", "Keep off") : copy("不同意", "Decline"), secondary: true) {
                            if value.request == nil { closeConsent(value) }
                            else { Task { await respond(value, agree: false) } }
                        }
                        .disabled(aiBusy)
                    }
                    .padding(.horizontal, 23)
                    .padding(.top, 10)
                    .padding(.bottom, 23)
                    .frame(maxWidth: 356)
                    .background(AlphaFriendStyle.cream, in: RoundedRectangle(cornerRadius: 24))
                    .padding(.horizontal, 24)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityIdentifier("alpha0-community-ai-consent")
                    .accessibilityAction(.escape) { closeConsent(value) }
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func consentDescription(_ purpose: AlphaFriendAIPurpose) -> String {
        if purpose == .notes {
            return copy("双方同意后，Nuri 才可使用这段对话整理笔记，范围包括历史消息。相关内容会发送给 AI 服务商。任何一方均可撤回。",
                        "Nuri may use this conversation for notes, including earlier messages, only after both parents agree. Relevant content goes to our AI provider. Either parent can withdraw permission.")
        }
        if conversation?.parent?.isVirtual == true {
            return copy("允许后，Nuri 会把这位 AI 家长发来的跨语言消息发送给 AI 服务商翻译，包括已有消息。你可以查看原文，并随时撤回。",
                        "If you agree, Nuri sends incoming messages from this AI parent in other languages, including earlier ones, to our AI provider for translation. You can show the original and withdraw permission any time.")
        }
        return copy("双方同意后，Nuri 会把对方之后发来的跨语言消息发送给 AI 服务商翻译。你仍可查看原文，任何一方均可撤回。",
                    "After both parents agree, Nuri sends new incoming messages in other languages to our AI provider for translation. You can show the original, and either parent can withdraw permission.")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copy("返回", "Back"))
            AlphaFriendAvatar(parent: conversation?.parent, size: 32)
            VStack(alignment: .leading, spacing: 0) {
                Text(conversation?.parent?.name(copy) ?? name).font(.system(size: 20, weight: .medium)).lineLimit(1)
                if conversation?.parent?.isVirtual == true {
                    Text(copy("AI 家长", "AI parent")).font(.system(size: 12))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(aiStatus).font(.system(size: 12, weight: .medium)).frame(width: 72, alignment: .leading)
            Button {
                if participation?.effective == true { Task { await revoke() } }
                else { openConsent() }
            } label: {
                Image(participation?.effective == true ? "AlphaCommunityParentAIOn" : "AlphaCommunityParentAIOff")
                    .resizable().frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(!canSend || participation == nil || aiBusy || waitingForNotes)
            .accessibilityLabel(aiStatus)
            .accessibilityHint(copy("开启前需要双方同意；任何一方都可以随时关闭。",
                                    "Both parents must agree first. Either can turn it off at any time."))
            .accessibilityAddTraits(participation?.effective == true ? .isSelected : [])
            .accessibilityIdentifier("alpha0-community-parent-ai")
        }
        .foregroundStyle(AlphaFriendStyle.secondary)
        .padding(.leading, 12).padding(.trailing, 24)
        .frame(minHeight: 60)
    }

    private var aiStatus: String {
        if participation?.effective == true { return copy("Nuri 参与中", "Nuri is on") }
        if waitingForNotes {
            return copy("等待对方同意", "Waiting for them")
        }
        return copy("Nuri 未参与", "Nuri is off")
    }

    private func messageRow(_ message: AlphaFriendMessage) -> some View {
        let incoming = message.sender == "parent"
        let eligible = incoming && currentTranslationScope != nil && currentTranslationScope == translationScope
        let translated = eligible ? translations[message.id] : nil
        return HStack(alignment: incoming ? .top : .bottom, spacing: 8) {
            if incoming { AlphaFriendAvatar(parent: conversation?.parent, size: 40) }
            else { Spacer(minLength: 18) }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(message.media) { item in
                    AlphaFriendMessagePhoto(service: service, copy: copy, id: item.id)
                }
                if let body = (originals.contains(message.id) ? nil : translated) ?? message.text.nonempty {
                    Text(body).font(.system(size: 16))
                }
                if translated != nil {
                    Button(originals.contains(message.id) ? copy("查看译文", "Show translation") : copy("查看原文", "Show original")) {
                        if originals.contains(message.id) { originals.remove(message.id) } else { originals.insert(message.id) }
                    }
                    .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.accent)
                } else if eligible && failedTranslations.contains(message.id) {
                    Button(copy("重试翻译", "Retry translation")) {
                        failedTranslations.remove(message.id)
                        updateTranslationScope(currentTranslationScope)
                    }
                    .font(.footnote).foregroundStyle(AlphaFriendStyle.accent)
                }
            }
            .padding(16)
            .background(incoming ? AlphaFriendStyle.cream : AlphaFriendStyle.coral.opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 18))
            .shadow(color: .black.opacity(incoming ? 0.1 : 0), radius: 4)
            .frame(maxWidth: incoming ? 306 : 258, alignment: incoming ? .leading : .trailing)
            .contextMenu {
                if incoming {
                    if canSend, !autoTranslate, preferenceVersion != nil, aiAllowed(),
                       AlphaFriendMessageLanguage.needsTranslation(message, to: copy.serverLanguage) {
                        Button(copy("开启消息自动翻译", "Turn on automatic translation")) { askingTranslationPreference = true }
                    } else if canSend, autoTranslate, aiAllowed(), currentTranslationScope == nil, !isWaitingForTranslation,
                       AlphaFriendMessageLanguage.needsTranslation(message, to: copy.serverLanguage) {
                        Button(copy("允许自动翻译", "Allow automatic translation")) { openConsent(.translation) }
                    }
                    if let request = participation?.requests.translation, request.myDecision == "allow" {
                        Button(copy("撤回翻译许可", "Withdraw translation consent"), role: .destructive) {
                            Task { await revoke(.translation) }
                        }
                    }
                    Button(copy("举报这条消息", "Report this message"), role: .destructive) {
                        reporting = ReportTarget(id: message.id)
                    }
                }
            }
            if incoming { Spacer(minLength: 0) }
        }
        .accessibilityIdentifier("alpha0-community-parent-message-\(message.seq)")
    }

    private func composerSurface<S: Shape>(_ shape: S) -> some View {
        ZStack {
            shape.fill(.regularMaterial)
            shape.fill(AlphaFriendStyle.cream.opacity(0.64))
        }
        .shadow(color: AlphaFriendStyle.secondary.opacity(0.18), radius: 8, y: 1)
        .allowsHitTesting(false)
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if hasLoaded && !canSend {
                Text(copy("你们已不再联系，不能再发送消息", "You're no longer connected and can't send messages"))
                    .font(.system(size: 12)).foregroundStyle(AlphaFriendStyle.secondary)
            }
            if !photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(photos) { photo in
                            if let image = UIImage(data: photo.jpeg) {
                                Image(uiImage: image).resizable().scaledToFill().frame(width: 54, height: 54).clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                    .overlay(alignment: .topTrailing) {
                                        Button {
                                            photos.removeAll { $0.id == photo.id }
                                        } label: {
                                            Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.5))
                                        }
                                        .disabled(sending)
                                        .accessibilityLabel(copy("移除图片", "Remove photo"))
                                    }
                            }
                        }
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 12) {
                Button {
                    focused = false
                    presentingPhotos = true
                } label: {
                    Image(systemName: "plus").font(.system(size: 17, weight: .light))
                        .frame(width: 56, height: 56)
                        .background { composerSurface(Circle()) }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend || sending || photos.count >= photoLimit)
                .accessibilityLabel(copy("添加图片", "Add photos"))
                HStack(spacing: 4) {
                    if recording != nil || transcribing {
                        Text(transcribing ? copy("正在转写…", "Transcribing…") : copy("录音中…", "Recording…"))
                            .foregroundStyle(AlphaFriendStyle.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        if recording != nil {
                            Button(copy("取消", "Cancel")) { discardRecording() }
                            Button(copy("停止", "Stop")) { Task { await stopRecording() } }
                        }
                    } else {
                        TextField(copy("聊聊最近的活动吧…", "Talk about recent activities…"), text: $draft)
                            .textFieldStyle(.plain)
                            .lineLimit(1)
                            .submitLabel(.send)
                            .focused($focused)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { focused = true }
                            .onSubmit { if canSend { Task { await sendMessage() } } }
                            .accessibilityIdentifier("alpha0-community-parent-draft")
                        if !text.isEmpty || !photos.isEmpty {
                            Button { Task { await sendMessage() } } label: {
                                Image(systemName: "arrow.up.circle.fill").font(.system(size: 24))
                                    .foregroundStyle(AlphaFriendStyle.coral)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(copy("发送", "Send"))
                            .accessibilityIdentifier("alpha0-community-parent-send")
                        } else {
                            Button { startRecording() } label: {
                                Image(systemName: "mic").font(.system(size: 20))
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(copy("语音输入", "Voice input"))
                        }
                    }
                }
                .padding(.leading, 18).padding(.trailing, 10)
                .frame(maxWidth: .infinity, minHeight: 56)
                .background { composerSurface(Capsule()) }
                .disabled(!canSend || sending || transcribing)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 8)
    }

    private func load(history: Bool = false, quietly: Bool = false) async {
        guard !loading else { return }
        loading = true
        if !quietly { error = nil }
        defer { loading = false }
        do {
            let resolvedID: String
            if let current = conversationID {
                resolvedID = try service.pathID(current)
            } else {
                let requestID = key("conversation:\(parentID)")
                let opened: AlphaFriendConversationWrite = try await service.send("/conversations", body: .init(
                    target_parent_id: try service.pathID(parentID), client_request_id: requestID))
                guard opened.conversation.parent?.visibleID == parentID else { throw AlphaAPIError.invalidResponse }
                resolvedID = try service.pathID(opened.conversation.id)
                if !Task.isCancelled { conversation = opened.conversation }
            }
            let endpoint = "/conversations/\(resolvedID)"
            let requested = history ? nextCursor : nil
            var query = ["page_size": "50"]
            if history {
                guard let requested, !historicalCursors.contains(requested) else { return }
                query["cursor"] = requested
            }
            let requestQuery = query
            async let page: AlphaFriendMessages = service.get(endpoint + "/messages", requestQuery)
            async let ai: AlphaFriendAIParticipation? = try? service.get(endpoint + "/ai-participation")
            async let prefs: AlphaFriendPreferences? = try? service.get("/preferences")
            let (list, remoteState, preferences) = try await (page, ai, prefs)
            guard active, !Task.isCancelled, list.conversation.id == resolvedID else { return }
            if let remoteParent = list.conversation.parent?.visibleID, remoteParent != parentID {
                throw AlphaAPIError.invalidResponse
            }
            if history || nextCursor == nil && !hasLoaded {
                if let requested { historicalCursors.insert(requested) }
                nextCursor = list.hasMore ? list.nextCursor : nil
                if let nextCursor, historicalCursors.contains(nextCursor) { self.nextCursor = nil }
            }
            var indexed = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
            for item in list.items where item.conversationID == resolvedID { indexed[item.id] = item }
            messages = indexed.values.sorted { $0.seq < $1.seq }
            conversation = list.conversation
            participation = remoteState?.conversationID == resolvedID ? remoteState : nil
            autoTranslate = preferences?.autoTranslate == true
            preferenceVersion = preferences?.version
            updateTranslationScope(currentTranslationScope)
            hasLoaded = true
            if !history, let last = list.items.map(\.seq).max(), last > receivedThrough {
                let receipt: AlphaFriendEmpty? = try? await service.send(endpoint + "/read-cursor", method: "PUT",
                                                                        body: .init(last_read_seq: last))
                if active, receipt != nil { receivedThrough = last }
            }
            if !presentedTarget {
                presentedTarget = true
                await onTargetShown?()
            }
            presentConsentIfNeeded()
        } catch {
            if !Task.isCancelled { updateTranslationScope(nil); participation = nil }
            if !quietly && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func sendMessage() async {
        guard !sending, canSend, let conversation, !text.isEmpty || !photos.isEmpty else { return }
        sending = true
        error = nil
        let body = text
        let photoIDs = photos.map(\.id)
        let operation = "message:\(body):\(photoIDs)"
        defer { sending = false }
        do {
            let id = try service.pathID(conversation.id)
            var attached: [String] = []
            for photoID in photoIDs {
                guard let index = photos.firstIndex(where: { $0.id == photoID }) else { return }
                if let mediaID = photos[index].mediaID {
                    attached.append(mediaID)
                    continue
                }
                let data = "data:image/jpeg;base64," + photos[index].jpeg.base64EncodedString()
                let upload: AlphaFriendMediaWrite = try await service.send("/media", timeout: 45, body: .init(
                    client_request_id: key("media:\(photoID)"), purpose: "message", data_uri: data))
                guard active, !Task.isCancelled, photos.indices.contains(index), photos[index].id == photoID else { return }
                photos[index].mediaID = try service.pathID(upload.media.id)
                attached.append(upload.media.id)
            }
            let result: AlphaFriendMessageWrite = try await service.send("/conversations/\(id)/messages", body: .init(
                client_message_id: key(operation), text: body, media_ids: attached.isEmpty ? nil : attached,
                language: AlphaFriendMessageLanguage.detected(body) ?? copy.serverLanguage))
            guard active, !Task.isCancelled, result.message.conversationID == id else { return }
            if !messages.contains(where: { $0.id == result.message.id }) {
                messages.append(result.message)
                messages.sort { $0.seq < $1.seq }
            }
            if text == body { draft = "" }
            photos.removeAll { photoIDs.contains($0.id) }
            requestKeys.removeValue(forKey: operation)
            for photoID in photoIDs { requestKeys.removeValue(forKey: "media:\(photoID)") }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func key(_ operation: String) -> String {
        if let key = requestKeys[operation] { return key }
        let key = UUID().uuidString.lowercased()
        requestKeys[operation] = key
        return key
    }

    private func pendingDecision(_ purpose: AlphaFriendAIPurpose, in state: AlphaFriendAIParticipation)
    -> AlphaFriendAIParticipation.Request? {
        guard let request = state.request(purpose), state.matches(request, purpose: purpose),
              request.state == "pending", request.initiatedBy == "parent", request.myDecision == "pending" else { return nil }
        return request
    }

    private func offerKey(for purpose: AlphaFriendAIPurpose, in state: AlphaFriendAIParticipation) -> String {
        "swiftAlpha.community.choice.\(service.accountID ?? "local").\(state.conversationID).\(purpose.rawValue).\(state.noticeVersion)"
    }

    private func presentConsentIfNeeded() {
        guard active, scenePhase == .active, canSend, !aiBusy, !sending, !focused, recording == nil,
              !presentingPhotos, reporting == nil, !askingTranslationPreference, !changingTranslationPreference,
              let state = participation, state.conversationID == conversation?.id else { return }
        if let consent, !ownsConsent(consent) { self.consent = nil }
        guard consent == nil else { return }
        let purposes: [AlphaFriendAIPurpose] = [.notes, .translation]
        let incoming = purposes.compactMap { purpose in pendingDecision(purpose, in: state).map { (purpose, $0) } }
        let ordered = incoming.sorted { first, second in
            first.1.id == highlightedRequestID && second.1.id != highlightedRequestID
        }
        for (purpose, request) in ordered where presentedChoices.insert(request.id).inserted {
            openConsent(purpose)
            return
        }
        guard aiAllowed() else { return }
        for purpose in purposes {
            guard state.request(purpose) == nil else { continue }
            let eligible = purpose == .notes ? state.notesOfferEligible == true && !state.effective : canOfferTranslation
            guard eligible else { continue }
            let key = offerKey(for: purpose, in: state)
            if service.accountID != nil && UserDefaults.standard.bool(forKey: key) { continue }
            guard presentedChoices.insert(key).inserted else { continue }
            openConsent(purpose, offerKey: key)
            return
        }
    }

    private func openConsent(_ purpose: AlphaFriendAIPurpose = .notes, offerKey: String? = nil) {
        guard active, scenePhase == .active, let state = participation, state.conversationID == conversation?.id,
              !state.noticeVersion.isEmpty, canSend, !aiBusy, consent == nil else { return }
        let request = pendingDecision(purpose, in: state)
        guard request != nil || state.request(purpose) == nil else { return }
        focused = false
        consentError = nil
        consent = Consent(conversationID: state.conversationID, epoch: state.epoch, noticeVersion: state.noticeVersion,
                          purpose: purpose, request: request, offerKey: offerKey)
    }

    private func closeConsent(_ value: Consent) {
        guard !aiBusy, consent?.id == value.id else { return }
        if let offerKey = value.offerKey, service.accountID != nil { UserDefaults.standard.set(true, forKey: offerKey) }
        consentError = nil
        consent = nil
        presentConsentIfNeeded()
    }

    private func ownsConsent(_ value: Consent) -> Bool {
        guard active, scenePhase == .active, canSend, consent?.id == value.id, let state = participation,
              state.conversationID == value.conversationID, state.epoch == value.epoch, state.noticeVersion == value.noticeVersion else { return false }
        if let request = value.request {
            guard let current = pendingDecision(value.purpose, in: state) else { return false }
            return request.id == current.id && request.version == current.version
        }
        return state.request(value.purpose) == nil
    }

    private func respond(_ value: Consent, agree: Bool) async {
        guard ownsConsent(value), !aiBusy, value.request != nil || agree else { return }
        if agree && !aiAllowed() {
            consentError = copy("需要先允许使用 AI 功能", "AI permission is needed first")
            return
        }
        aiBusy = true
        consentError = nil
        defer { aiBusy = false; presentConsentIfNeeded() }
        do {
            if let request = value.request {
                try await decide(request, consent: value, agree: agree)
            } else {
                let id = try service.pathID(value.conversationID)
                let operation = "consent:\(value.purpose.rawValue):\(id):\(value.epoch):\(value.noticeVersion)"
                let result: AlphaFriendAIResponse = try await service.send("/conversations/\(id)/ai-consent-requests",
                    body: .init(client_request_id: key(operation), notice_version: value.noticeVersion, purpose: value.purpose.rawValue))
                guard validConsentResponse(result.request, for: value), ["pending", "effective"].contains(result.request.state) else {
                    throw AlphaAPIError.invalidResponse
                }
                requestKeys.removeValue(forKey: operation)
                if result.request.myDecision == "pending", ownsConsent(value), aiAllowed() {
                    try await decide(result.request, consent: value, agree: true)
                }
            }
            guard active, consent?.id == value.id, !Task.isCancelled else { return }
            if let state = participation, service.accountID != nil {
                UserDefaults.standard.set(true, forKey: offerKey(for: value.purpose, in: state))
            }
            consent = nil
            await load()
        } catch {
            if active, consent?.id == value.id, !Task.isCancelled { consentError = error.localizedDescription }
        }
    }

    private func validConsentResponse(_ request: AlphaFriendAIParticipation.Request, for value: Consent) -> Bool {
        request.purpose == value.purpose.rawValue && request.conversationID == value.conversationID
            && request.epoch == value.epoch && request.noticeVersion == value.noticeVersion
    }

    private func decide(_ request: AlphaFriendAIParticipation.Request, consent: Consent, agree: Bool) async throws {
        let id = try service.pathID(request.id)
        let decision = agree ? "allow" : "decline"
        let operation = "decision:\(id):\(request.version):\(decision)"
        let result: AlphaFriendAIResponse = try await service.send("/ai-consent-requests/\(id)/my-decision", method: "PUT",
            body: .init(client_request_id: key(operation), decision: decision,
                        expected_version: request.version, notice_version: consent.noticeVersion))
        guard result.request.id == id, validConsentResponse(result.request, for: consent),
              result.request.myDecision == decision else {
            throw AlphaAPIError.invalidResponse
        }
        requestKeys.removeValue(forKey: operation)
    }

    private func enableTranslationPreference() async {
        guard active, scenePhase == .active, !changingTranslationPreference, aiAllowed(), !autoTranslate,
              let version = preferenceVersion else { return }
        changingTranslationPreference = true
        defer { changingTranslationPreference = false; presentConsentIfNeeded() }
        do {
            let result: AlphaFriendPreferences = try await service.send("/preferences", method: "PATCH",
                body: .init(expected_version: version, auto_translate_messages: true))
            guard active, !Task.isCancelled else { return }
            autoTranslate = result.autoTranslate
            preferenceVersion = result.version
            updateTranslationScope(currentTranslationScope)
        } catch {
            if active && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func revoke(_ purpose: AlphaFriendAIPurpose = .notes) async {
        guard active, !aiBusy, let id = conversation?.id, let previous = participation else { return }
        aiBusy = true
        if service.accountID != nil { UserDefaults.standard.set(true, forKey: offerKey(for: purpose, in: previous)) }
        translationPausedEpoch = previous.epoch
        updateTranslationScope(nil)
        participation = nil
        defer { aiBusy = false }
        do {
            try await service.delete("/conversations/\(service.pathID(id))/ai-participation", query: ["purpose": purpose.rawValue])
            if active { await load() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func stopTranslationWork() {
        translationTask?.cancel()
        translationTask = nil
        translationWorkID = nil
    }

    private func updateTranslationScope(_ scope: AlphaFriendTranslationScope?) {
        if scope != translationScope {
            stopTranslationWork()
            translations = [:]
            originals = []
            failedTranslations = []
            translationScope = scope
        }
        guard active, !Task.isCancelled, scenePhase == .active, translationTask == nil, let scope else { return }
        // A failed request is retryable, but the regular 15s history poll must
        // never generate an unlimited series of provider calls.
        let pending = messages.reversed().filter {
            translations[$0.id] == nil && !failedTranslations.contains($0.id)
                && scope.covers($0) && UUID(uuidString: $0.id) != nil
                && AlphaFriendMessageLanguage.needsTranslation($0, to: scope.language)
        }
        guard !pending.isEmpty else { return }
        let revision = UUID()
        translationWorkID = revision
        translationTask = Task {
            await translate(pending, scope: scope, revision: revision)
            if translationWorkID == revision {
                translationTask = nil
                translationWorkID = nil
                if !Task.isCancelled { updateTranslationScope(currentTranslationScope) }
            }
        }
    }

    private func translate(_ items: [AlphaFriendMessage], scope: AlphaFriendTranslationScope, revision: UUID) async {
        func stillAllowed() -> Bool {
            active && !Task.isCancelled && scenePhase == .active &&
                translationWorkID == revision && currentTranslationScope == scope
        }
        for message in items {
            guard stillAllowed() else { return }
            guard let id = try? service.pathID(message.id) else { continue }
            let operation = "translation:\(scope.requestID):\(id):\(scope.language)"
            let body = AlphaFriendWrite(client_request_id: key(operation), ai_consent_version: AlphaAPI.aiConsentVersion,
                                        target_language: scope.language)
            do {
                let result: AlphaFriendTranslation = try await AlphaAPI.retryCommunityTranslation(while: stillAllowed) {
                    try await service.send("/messages/\(id)/translations", timeout: 30, body: body)
                }
                guard stillAllowed() else { return }
                guard result.messageID == id, result.original.text == message.text,
                      result.translation.targetLanguage == scope.language, result.translation.kind == "translation",
                      result.translation.state == "succeeded", let text = result.translation.text.nonempty,
                      text != message.text.nonempty else {
                    // The server can replay a successful but untranslated result
                    // for the same idempotency key. Allow a fresh explicit retry.
                    requestKeys.removeValue(forKey: operation)
                    failedTranslations.insert(id)
                    continue
                }
                translations[id] = text
            } catch AlphaAPIError.http(403, _) {
                guard stillAllowed() else { return }
                translationPausedEpoch = scope.epoch
                updateTranslationScope(nil)
                return
            } catch {
                guard stillAllowed() else { return }
                failedTranslations.insert(id)
            }
        }
    }

    private func startRecording() {
        guard canSend, aiAllowed(), !transcribing, recording == nil else {
            error = copy("需要先允许使用 AI 功能", "AI permission is needed first")
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { allowed in
            Task { @MainActor in
                guard active, aiAllowed(), canSend else { return }
                guard allowed else { error = copy("请在设置中允许使用麦克风", "Allow microphone access in Settings"); return }
                do {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
                    recordingURL = url
                    try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
                    try AVAudioSession.sharedInstance().setActive(true)
                    let value = try AVAudioRecorder(url: url, settings: [
                        AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 16_000,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24_000,
                    ])
                    guard value.record(forDuration: 120) else { throw AlphaAPIError.invalidResponse }
                    recording = value
                } catch {
                    self.error = error.localizedDescription
                    discardRecording()
                }
            }
        }
    }

    private func stopRecording() async {
        guard let recorder = recording, let url = recordingURL, !transcribing else { return }
        recorder.stop()
        recording = nil
        recordingURL = nil
        transcribing = true
        defer {
            transcribing = false
            try? FileManager.default.removeItem(at: url)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        do {
            guard aiAllowed() else { return }
            let bytes = try Data(contentsOf: url)
            guard !bytes.isEmpty, bytes.count <= 1_000_000 else { throw AlphaAPIError.invalidRequest }
            let result: AlphaFriendTranscription = try await service.send("/transcriptions", timeout: 45, body: .init(
                client_request_id: UUID().uuidString.lowercased(), audio_base64: "data:audio/mp4;base64," + bytes.base64EncodedString(),
                locale: copy.serverLanguage, ai_consent_version: "2026-10-01.1"))
            if active, aiAllowed(), !Task.isCancelled {
                draft = [text, result.text].filter { !$0.isEmpty }.joined(separator: " ")
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func discardRecording() {
        guard let url = recordingURL else { return }
        recording?.stop()
        recording = nil
        recordingURL = nil
        try? FileManager.default.removeItem(at: url)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private struct AlphaFriendPhotoAccess: Decodable, Sendable {
    struct Access: Decodable, Sendable {
        let url: String
        let expiration: Int
        enum CodingKeys: String, CodingKey { case url; case expiration = "expires_in_s" }
    }
    let access: Access
}

@MainActor
private struct AlphaFriendMessagePhoto: View {
    let service: AlphaFriendsService
    let copy: AlphaFriendCopy
    let id: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Text(copy("图片", "Photo")).font(.system(size: 12))
                    .foregroundStyle(AlphaFriendStyle.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 200, height: 200)
        .background(AlphaFriendStyle.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityLabel(copy("图片", "Photo"))
        .task(id: id) { await loadPhoto() }
    }

    private func loadPhoto() async {
        image = nil
        do {
            let key = try service.pathID(id)
            let reply: AlphaFriendPhotoAccess = try await service.get("/media/\(key)/access")
            guard !Task.isCancelled, reply.access.expiration > 0,
                  let parts = URLComponents(string: reply.access.url), parts.scheme?.lowercased() == "https",
                  parts.host?.isEmpty == false, parts.user == nil, parts.password == nil, let url = parts.url else { return }
            let session = URLSession(configuration: .ephemeral, delegate: AlphaNoRedirects(), delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let (bytes, response) = try await session.data(from: url)
            guard !Task.isCancelled, let http = response as? HTTPURLResponse,
                  http.statusCode == 200, http.mimeType?.hasPrefix("image/") == true, bytes.count <= 2_000_000 else { return }
            image = UIImage(data: bytes)
        } catch { /* Keep a photo cell with an accessible fallback for expired media. */ }
    }
}

private struct AlphaFriendPhotoPicker: UIViewControllerRepresentable {
    let available: Int
    let selected: ([Data]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = available
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(selected: selected, dismiss: { dismiss() }) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let selected: ([Data]) -> Void
        private let dismiss: () -> Void

        init(selected: @escaping ([Data]) -> Void, dismiss: @escaping () -> Void) {
            self.selected = selected
            self.dismiss = dismiss
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !results.isEmpty else { dismiss(); return }
            Task { @MainActor in
                var photos: [Data] = []
                for result in results {
                    if let photo = await Self.preparedPhoto(result.itemProvider) { photos.append(photo) }
                }
                selected(photos)
                dismiss()
            }
        }

        private static func preparedPhoto(_ provider: NSItemProvider) async -> Data? {
            await withCheckedContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { file, _ in
                    // PHPicker owns the temporary file. Read it inside this callback.
                    continuation.resume(returning: file.flatMap(Self.jpeg))
                }
            }
        }

        private static func jpeg(_ file: URL) -> Data? {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 25 * 1024 * 1024,
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            for limit in [1280, 960, 640] {
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: limit,
                ] as CFDictionary) else { continue }
                if let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.76), jpeg.count <= 215_000 { return jpeg }
            }
            return nil
        }
    }
}

@MainActor
struct AlphaFriendNotificationDestination: View {
    private enum Destination {
        case invitations
        case conversation(AlphaFriendConversation)
    }

    let invitationID: String?
    let conversationID: String?
    let consentRequestID: String?
    let token: String
    let language: String
    let aiAllowed: () -> Bool
    let onUnauthorized: () -> Void
    let onTargetShown: () async -> Void
    var accountID: String? = nil
    @State private var destination: Destination?
    @State private var loading = false
    @State private var error: String?

    private var copy: AlphaFriendCopy { .init(language: language) }
    private var service: AlphaFriendsService { .init(token: token, accountID: accountID, onUnauthorized: onUnauthorized) }

    var body: some View {
        Group {
            switch destination {
            case .invitations:
                AlphaFriendContacts(service: service, copy: copy, pending: 0, aiAllowed: aiAllowed,
                                    invitations: true, onTargetShown: onTargetShown)
            case .conversation(let value):
                if let parent = value.parent, let id = parent.visibleID {
                    AlphaFriendChat(service: service, copy: copy, parentID: id, name: parent.name(copy),
                                    initialConversationID: value.id, aiAllowed: aiAllowed,
                                    highlightedRequestID: consentRequestID, onTargetShown: onTargetShown)
                }
            case nil:
                AlphaFriendFeedback(loading: loading, error: error, retry: { Task { await load() } }, copy: copy)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { if destination == nil { await load() } }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            if let invitationID {
                // The notification resolver already verified that this account owns the target.
                _ = try service.pathID(invitationID)
                if !Task.isCancelled { destination = .invitations }
            } else if let conversationID {
                let id = try service.pathID(conversationID)
                let page: AlphaFriendMessages = try await service.get("/conversations/\(id)/messages", ["page_size": "1"])
                guard page.conversation.id == id, page.conversation.parent?.visibleID != nil else {
                    throw AlphaAPIError.invalidResponse
                }
                if !Task.isCancelled { destination = .conversation(page.conversation) }
            } else {
                throw AlphaAPIError.invalidResponse
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

// Figma 188:63013 / 188:63068. Private account context is read only on
// the owner's screen. Do not add these fields to AlphaFriendParent or writes.
@MainActor
struct AlphaOwnCommunityProfile: View {
    let token: String
    let language: String
    let owner: String
    let onUnauthorized: () -> Void
    var initialIntents: [String]? = nil
    var onContinue: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var account: Account?
    @State private var childrenLabel: String?
    @State private var profile: AlphaFriendParent?
    @State private var about = ""
    @State private var intents = Set<AlphaFriendIntent>()
    @State private var loading = true
    @State private var saving = false
    @State private var editing = false
    @State private var detailPresented = false
    @State private var error: String?
    @State private var needsReload = false
    @State private var generation = UUID()
    @FocusState private var typing: Bool

    private var copy: AlphaFriendCopy { AlphaFriendCopy(language: language) }
    private let api = AlphaAPI()
    private let route = "/community/v1/profiles/me"
    private let order: [AlphaFriendIntent] = [.talk, .nearby, .casual, .ideas, .similar, .outings]

    private struct Account: Decodable {
        let user: AlphaUser
        let hobbies: String?
        enum Keys: CodingKey { case hobbies }
        init(from decoder: Decoder) throws {
            user = try AlphaUser(from: decoder)
            hobbies = try decoder.container(keyedBy: Keys.self).decodeIfPresent(String.self, forKey: .hobbies)
        }
    }

    // Only these two fields can be edited in P41. Account details never cross
    // the boundary. The existing consent-aware editor handles first creation.
    private struct Change: Encodable {
        let about: String?
        let intents: [String]?
        let expected_version: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    if loading {
                        ProgressView().padding(.top, 36)
                    } else if let profile {
                        card(profile)
                    } else if !needsReload {
                        AlphaFriendsButton(copy("完善我的档案", "Complete my profile")) { detailPresented = true }
                            .accessibilityIdentifier("p41-create")
                    }
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(AlphaFriendStyle.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal)
                        if needsReload {
                            AlphaFriendsButton(copy("重新加载档案", "Reload profile"), secondary: true) {
                                generation = UUID()
                            }.accessibilityIdentifier("p41-reload")
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12).padding(.vertical, 16)
            }
            if profile != nil && !loading {
                AlphaFriendsButton(saving ? copy("正在保存…", "Saving…") : copy("保存", "Save")) {
                    typing = false
                    if editing { Task { await save() } } else { finish() }
                }
                .disabled(saving || needsReload || about.unicodeScalars.count > 300)
                .padding(.bottom, 6)
                .accessibilityIdentifier("p41-save")
            }
        }
        .foregroundStyle(AlphaFriendStyle.ink)
        .background {
            GeometryReader { geometry in
                Image("AlphaSettingsBackdrop").resizable().scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    .overlay(AlphaFriendStyle.cream.opacity(0.78)).overlay(.white.opacity(0.5))
            }.ignoresSafeArea().accessibilityHidden(true)
        }
        .navigationBarHidden(true)
        .interactiveDismissDisabled(saving)
        .task(id: generation) { await load() }
        .sheet(isPresented: $detailPresented) {
            AlphaCommunityProfileEditor(token: token, language: copy.serverLanguage,
                                        onUnauthorized: onUnauthorized,
                                        initialIntents: profile == nil ? initialIntents : nil) {
                generation = UUID()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                if editing, let profile { reset(profile); typing = false }
                else { dismiss() }
            } label: {
                Image("AlphaSettingsBack").resizable().frame(width: 20, height: 20)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(saving)
            .accessibilityLabel(copy("返回", "Back")).accessibilityIdentifier("p41-back")
            Text(copy("我的档案", "My profile")).font(NuriTheme.font(20))
                .foregroundStyle(AlphaFriendStyle.secondary).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let user = account?.user {
                Button { detailPresented = true } label: {
                    AlphaProfilePortrait(user: user, name: user.nickname ?? profile?.displayName ?? "", size: 32)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(editing || saving || loading || needsReload)
                .accessibilityLabel(copy("编辑社区名字和身份", "Edit community name and role"))
                .accessibilityIdentifier("p41-identity")
            }
        }
        .padding(.leading, 12).padding(.trailing, 24).frame(minHeight: 60)
    }

    private func card(_ parent: AlphaFriendParent) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(copy("我的档案", "My profile"))
                Spacer()
                if editing {
                    Text(copy("编辑中", "Editing"))
                } else {
                    Button(copy("编辑", "Edit")) { editing = true }
                        .frame(minWidth: 72, minHeight: 40, alignment: .trailing)
                        .buttonStyle(.plain).accessibilityIdentifier("p41-edit")
                }
            }
            .font(NuriTheme.font(12).weight(.medium)).foregroundStyle(AlphaFriendStyle.secondary)
            .frame(minHeight: 40)
            HStack(alignment: .top, spacing: 20) {
                ZStack(alignment: .topLeading) {
                    Image("AlphaCommunityProfileBackground").resizable().frame(width: 104, height: 104)
                    Image("AlphaCommunityProfileHead").resizable().frame(width: 82.333, height: 71.933)
                        .offset(x: 10.4, y: 32.067)
                }.frame(width: 104, height: 104).clipShape(Circle()).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(parent.displayName).font(NuriTheme.font(36, bold: true))
                        .lineLimit(2).minimumScaleFactor(0.58).frame(minHeight: 46)
                    if !parent.city.isEmpty {
                        Text(parent.city).font(NuriTheme.font(14).weight(.medium))
                            .foregroundStyle(AlphaFriendStyle.secondary)
                    }
                    if let interests = account?.hobbies?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty {
                        Text(interests).font(NuriTheme.font(12).weight(.medium))
                            .foregroundStyle(AlphaFriendStyle.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            rule
            Text(copy("我的生活", "My life")).font(NuriTheme.font(18).weight(.medium)).frame(minHeight: 26)
            HStack(alignment: .top, spacing: 16) {
                detail(copy("我的小孩", "My children"), childrenLabel ?? copy("正在读取…", "Loading…"))
                // No lifestyle field exists in either current profile contract.
                detail(copy("生活节奏", "Daily rhythm"), copy("暂无资料", "Not provided"))
            }
            rule
            VStack(alignment: .leading, spacing: 4) {
                Text(copy("关于我", "About me")).font(NuriTheme.font(16).weight(.medium)).frame(minHeight: 24)
                if editing {
                    aboutField
                    if about.unicodeScalars.count > 300 {
                        Text(copy("最多 300 个字符。", "Use up to 300 characters.")).font(.footnote)
                    }
                } else {
                    Text(parent.about.isEmpty ? copy("还没有写介绍", "No introduction yet") : "“\(parent.about)”")
                        .font(NuriTheme.font(18)).fixedSize(horizontal: false, vertical: true).frame(minHeight: 26)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(copy("希望和新朋友一起", "With new friends, I'd like to…"))
                    .font(NuriTheme.font(16).weight(.medium)).frame(minHeight: 24)
                if editing {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach([0, 3], id: \.self) { first in
                            HStack(spacing: 8) {
                                ForEach(first..<(first + 3), id: \.self) { index in
                                    choice(order[index], width: index == 0 || index == 3 ? 123.33 : 88)
                                }
                            }
                        }
                    }.padding(.vertical, 4)
                } else if intents.isEmpty {
                    Text(copy("暂未选择", "None selected")).font(NuriTheme.font(14))
                        .foregroundStyle(AlphaFriendStyle.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 123.33), spacing: 8)],
                              alignment: .leading, spacing: 8) {
                        ForEach(order.filter(intents.contains), id: \.self) { choice($0, width: 123.33) }
                    }
                }
            }
        }
        .disabled(saving || needsReload)
        .padding(.horizontal, 24).padding(.top, 32).padding(.bottom, editing ? 19 : 22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(AlphaCommunityHubCard())
    }

    private var rule: some View {
        Color(red: 77 / 255, green: 64 / 255, blue: 92 / 255).opacity(0.22).frame(height: 1)
    }

    private func detail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(NuriTheme.font(16).weight(.medium)).frame(minHeight: 24)
            Text(value).font(NuriTheme.font(12)).frame(minHeight: 18)
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(AlphaFriendStyle.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var aboutField: some View {
        Group {
            if #available(iOS 16.0, *) {
                TextField(copy("写一点关于自己的事", "A little about yourself"), text: $about, axis: .vertical)
                    .lineLimit(1...7).padding(12)
            } else {
                TextEditor(text: $about).padding(4).frame(height: 88)
            }
        }
        .focused($typing).font(NuriTheme.font(14)).foregroundStyle(AlphaFriendStyle.secondary)
        .frame(minHeight: 44)
        .background(Color(red: 1, green: 250 / 255, blue: 245 / 255).opacity(0.9))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(AlphaFriendStyle.ink.opacity(0.25)) }
        .accessibilityLabel(copy("关于我", "About me")).accessibilityIdentifier("p41-about")
    }

    @ViewBuilder private func choice(_ key: AlphaFriendIntent, width: CGFloat) -> some View {
        let active = intents.contains(key)
        let label: String = {
            switch key {
            case .talk: return copy("聊聊育儿心事", "Parenting chats")
            case .nearby: return copy("在我附近", "Nearby")
            case .casual: return copy("随便聊聊", "Just chat")
            case .ideas: return copy("交流育儿智慧", "Parenting ideas")
            case .similar: return copy("经历相似", "Similar lives")
            case .outings: return copy("一起遛娃", "Outings")
            }
        }()
        let chip = Text(label).font(NuriTheme.font(16)).lineLimit(1).minimumScaleFactor(0.65)
            .padding(.horizontal, 5).frame(maxWidth: width, minHeight: 36)
            .foregroundStyle(active ? .white : AlphaFriendStyle.ink)
            .background(active ? AlphaFriendStyle.selected : AlphaFriendStyle.cream, in: Capsule())
        if editing {
            Button {
                if active { intents.remove(key) } else { intents.insert(key) }
            } label: { chip.contentShape(Rectangle()) }
            .buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("p41-intent-" + key.rawValue)
        } else { chip }
    }

    private func stages(_ rows: [AlphaOnboarding.CloudChild]) -> String {
        if rows.isEmpty { return copy("暂未添加", "None added") }
        let today = AlphaOnboarding.today
        return rows.map { row -> String in
            guard let value = row.birthDate, let birth = AlphaOnboarding.parseDate(value) else {
                return copy("年龄待补充", "Age not provided")
            }
            if birth > today { return copy("待出生", "Expecting") }
            let calendar = AlphaOnboarding.calendar
            let months = calendar.dateComponents([.month], from: birth, to: today).month ?? 0
            if months < 1 { return copy("未满月", "Under a month") }
            if months < 24 { return copy("\(months) 个月", months == 1 ? "1 month" : "\(months) months") }
            let years = months / 12
            return copy("\(years) 岁", "\(years) years")
        }.joined(separator: copy("、", ", "))
    }

    private func reset(_ value: AlphaFriendParent) {
        profile = value
        about = value.about
        intents = Set(value.intents.compactMap(AlphaFriendIntent.init(rawValue:)))
        editing = false
        error = nil
        needsReload = false
    }

    private func load() async {
        let request = generation
        loading = true
        needsReload = false
        error = nil
        account = nil
        profile = nil
        childrenLabel = nil
        editing = false
        defer { if generation == request { loading = false } }
        do {
            let me: Account = try await api.get("/auth/me", token: token)
            guard !owner.isEmpty, me.user.id == owner else { throw AlphaAPIError.unauthorized }
            let reply: AlphaFriendProfile = try await api.get(route, token: token)
            guard generation == request, !Task.isCancelled else { return }
            account = me
            guard reply.exists else {
                guard reply.profile == nil else { throw AlphaAPIError.invalidResponse }
                return
            }
            guard let current = reply.profile, current.visibleID != nil, (current.version ?? 0) > 0 else {
                throw AlphaAPIError.invalidResponse
            }
            reset(current)
            loading = false
            do {
                let rows: [AlphaOnboarding.CloudChild] = try await api.get("/children", token: token)
                guard generation == request, !Task.isCancelled else { return }
                childrenLabel = stages(try AlphaOnboarding.CloudChild.checked(rows, owner: owner))
            } catch AlphaAPIError.unauthorized {
                throw AlphaAPIError.unauthorized
            } catch {
                guard generation == request, !Task.isCancelled else { return }
                childrenLabel = copy("暂时无法读取", "Unavailable")
            }
        } catch AlphaAPIError.unauthorized {
            if !Task.isCancelled, generation == request { onUnauthorized() }
        } catch {
            guard generation == request, !Task.isCancelled else { return }
            needsReload = true
            self.error = copy("暂时无法读取档案，请重试。", "Could not load your profile. Try again.")
        }
    }

    private func finish() {
        if let onContinue { onContinue() } else { dismiss() }
    }

    private func save() async {
        guard !saving, editing, !loading, !needsReload, account?.user.id == owner,
              let profile, let version = profile.version, version > 0,
              let publicID = profile.visibleID, about.unicodeScalars.count <= 300 else { return }
        let bio = about.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected = AlphaFriendIntent.allCases.filter(intents.contains).map(\.rawValue)
        let unknown = profile.intents.filter { AlphaFriendIntent(rawValue: $0) == nil }
        let desired = selected + unknown
        let change = Change(about: bio == profile.about ? nil : bio,
                            intents: Set(desired) == Set(profile.intents) ? nil : desired,
                            expected_version: version)
        guard change.about != nil || change.intents != nil else { reset(profile); finish(); return }
        saving = true
        error = nil
        defer { saving = false }
        do {
            let current: AlphaUser = try await api.get("/auth/me", token: token)
            guard current.id == owner else { throw AlphaAPIError.unauthorized }
            try Task.checkCancellation()
            let reply: AlphaFriendProfile = try await api.send(route, method: "PATCH", token: token, body: change)
            guard reply.exists, let updated = reply.profile, updated.visibleID == publicID,
                  let savedVersion = updated.version, savedVersion > version,
                  updated.about == bio, Set(updated.intents) == Set(desired) else {
                throw AlphaAPIError.invalidResponse
            }
            let verified: AlphaFriendProfile = try await api.get(route, token: token)
            guard verified.exists, let stored = verified.profile, stored.visibleID == publicID,
                  stored.version == savedVersion, stored.about == bio, Set(stored.intents) == Set(desired)
            else { throw AlphaAPIError.invalidResponse }
            try Task.checkCancellation()
            reset(stored)
            finish()
        } catch is CancellationError {
            return
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch AlphaAPIError.http(409, _) {
            needsReload = true
            error = copy("档案已在其他设备更新，请重新加载。", "Your profile changed on another device. Reload it before editing.")
        } catch {
            self.error = copy("暂时无法确认保存，请重试。", "Could not confirm your changes. Please retry.")
        }
    }
}
