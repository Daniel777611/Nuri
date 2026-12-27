import Foundation
import SwiftUI
import UIKit

extension View {
    @MainActor
    func alphaPushRouting(
        userID: String,
        token: String,
        aiAllowed: Bool,
        chinese: Bool,
        languageCode: String,
        showingSettings: Bool = false,
        onOpenChat: @escaping (String) -> Void,
        onUnauthorized: @escaping () -> Void
    ) -> some View {
        modifier(AlphaPushRouting(userID: userID, token: token, aiAllowed: aiAllowed,
                                  chinese: chinese, languageCode: languageCode,
                                  showingSettings: showingSettings, onOpenChat: onOpenChat, onUnauthorized: onUnauthorized))
    }
}

// Resolve the window belonging to this exact workspace. During unlock,
// launch or a modal transition a different scene may have the key window.
@MainActor
private final class AlphaPushHost {
    weak var anchor: UIView?

    var canPresent: Bool {
        guard UIApplication.shared.applicationState == .active,
              UIApplication.shared.isProtectedDataAvailable,
              let window = anchor?.window, window.isKeyWindow, !window.isHidden,
              window.windowScene?.activationState == .foregroundActive,
              let root = window.rootViewController, root.viewIfLoaded?.window === window else { return false }
        return !root.isBeingDismissed && !root.isBeingPresented &&
            root.presentedViewController == nil && root.transitionCoordinator == nil
    }
}

@MainActor
private struct AlphaPushAnchor: UIViewRepresentable {
    let host: AlphaPushHost

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        host.anchor = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) { host.anchor = uiView }
}

@MainActor
private struct AlphaPushRouting: ViewModifier {
    let userID: String
    let token: String
    let aiAllowed: Bool
    let chinese: Bool
    let languageCode: String
    let showingSettings: Bool
    let onOpenChat: (String) -> Void
    let onUnauthorized: () -> Void

    @ObservedObject private var push = AlphaPush.shared
    @Environment(\.scenePhase) private var phase
    @State private var destination: AlphaPushRoute?
    @State private var host = AlphaPushHost()

    private struct Presentation: Equatable {
        let revision: Int
        let userID: String
        let token: String
        let active: Bool
        let visible: AlphaPushRoute?
    }

    func body(content: Content) -> some View {
        let request = Presentation(revision: push.routeRevision, userID: userID, token: token,
                                   active: phase == .active && !showingSettings, visible: destination)
        return content
            .background(AlphaPushAnchor(host: host).frame(width: 0, height: 0))
            .task(id: request) { @MainActor in
                guard !Task.isCancelled, request.active,
                      let route = push.pendingDestination(userID: userID, token: token) else { return }
                if request.visible == route {
                    _ = push.takeRoute(revision: request.revision, userID: userID, token: token)
                    return
                }
                guard request.visible == nil else { return }

                // Keep the tap in the account-bound queue through view rebuilds.
                // Let SwiftUI finish activation and any concurrent sheet/alert
                // presentation, then recheck in the same turn that consumes it.
                var delay: UInt64 = 150_000_000
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                    delay = 500_000_000
                    guard !Task.isCancelled, request.revision == push.routeRevision,
                          phase == .active, destination == nil,
                          push.pendingDestination(userID: userID, token: token) == route else { return }
                    guard host.canPresent else { continue }
                    destination = push.takeRoute(revision: request.revision, userID: userID, token: token)
                    return
                }
            }
            .onChange(of: token) { _ in destination = nil }
            .onChange(of: userID) { _ in destination = nil }
            .overlay {
                if let route = destination {
                    AlphaPushDestination(route: route, userID: userID, token: token,
                                         aiAllowed: aiAllowed, chinese: chinese, onUnauthorized: onUnauthorized,
                                         onOpenChat: { sessionID in
                                             guard destination == route else { return }
                                             destination = nil
                                             onOpenChat(sessionID)
                                         }, onExit: { destination = nil })
                        .id(route.id)
                        .environment(\.locale, Locale(identifier: languageCode))
                }
            }
    }
}

@MainActor
private struct AlphaPushDestination: View {
    let route: AlphaPushRoute
    let userID: String
    let token: String
    let aiAllowed: Bool
    let chinese: Bool
    let onUnauthorized: () -> Void

    let onOpenChat: (String) -> Void
    let onExit: () -> Void
    @State private var showingNotice = false
    @State private var attempt = 0
    @Environment(\.locale) private var locale
    @State private var state = Destination.loading
#if !NURI_PUBLIC
    @State private var readFriendNotification = false
    @State private var showingCommunity = false
#endif

    private enum Destination {
        case loading
        case details(Notice)
#if !NURI_PUBLIC
        case community(Notice, Target)
#endif
#if !NURI_PUBLIC
        case nearby(String?)
#endif
        case error(String, retry: Bool)
    }

    // Resolve ownership and the canonical session before choosing a presentation.
    // Chat belongs to the workspace. Only notices and recoverable errors use a sheet.
    var body: some View {
        ZStack {
            if !showingNotice, case .loading = state {
                ProgressView().padding(12).background(.regularMaterial, in: Circle())
            }
        }
        .sheet(isPresented: $showingNotice, onDismiss: onExit) {
            NavigationView { noticePage }.navigationViewStyle(.stack)
        }
        .task(id: attempt) {
            await load()
            guard !Task.isCancelled else { return }
            if case .loading = state { return }
            showingNotice = true
        }
    }

    private var noticePage: some View {
        Group {
            switch state {
            case .loading: ProgressView()
            case .details(let notice): noticeBody(notice)
#if !NURI_PUBLIC
            case .community(let notice, let target):
                communityBody(notice, target: target)
#endif
#if !NURI_PUBLIC
            case .nearby(let activityID):
                AlphaPushNearbyActivities(activityID: activityID, token: token, languageCode: locale.identifier,
                                          aiAllowed: aiAllowed, onUnauthorized: onUnauthorized)
#endif
            case .error(let message, let retry):
                VStack(spacing: 16) {
                    Text(message).multilineTextAlignment(.center)
                    if retry {
                        Button(t("重试", "Try again")) { attempt += 1 }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Alpha0Style.canvas.ignoresSafeArea())
        .navigationTitle("Nuri")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(t("关闭", "Close")) { showingNotice = false }.accessibilityIdentifier("notification-exit")
            }
        }
    }

    private func noticeBody(_ notice: Notice) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let title = notice.title { Text(title).font(.title2.weight(.semibold)) }
                if let content = notice.content { Text(content).textSelection(.enabled) }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

#if !NURI_PUBLIC
    @ViewBuilder
    private func communityBody(_ notice: Notice, target: Target) -> some View {
        if let route = target.friendRoute {
            AlphaFriendNotificationDestination(invitationID: route.invitation, conversationID: route.conversation,
                consentRequestID: route.consent, token: token, language: locale.identifier,
                aiAllowed: communityAIAllowed, onUnauthorized: onUnauthorized, onTargetShown: markFriendNotificationRead,
                accountID: userID)
        } else if let questionID = target.questionID, let id = UUID(uuidString: questionID),
           ["community_question", "community_reply"].contains(target.kind) {
            AlphaCommunityPushThread(
                questionID: id.uuidString.lowercased(),
                threadID: target.kind == "community_reply" && target.replyID == nil ? target.threadID : nil,
                replyID: target.replyID, commentID: target.commentID,
                notificationID: route.id, token: token, chinese: chinese, language: locale.identifier,
                aiAllowed: communityAIAllowed, onUnauthorized: onUnauthorized
            )
        } else {
            VStack(spacing: 0) {
                noticeBody(notice)
                NavigationLink(isActive: $showingCommunity) {
                    // The community hub normally lives on a tab and hides the
                    // native bar, so this notification entry needs its own exit.
                    VStack(alignment: .leading, spacing: 0) {
                        Button { showingCommunity = false } label: {
                            Label(t("返回", "Back"), systemImage: "chevron.left")
                                .frame(minHeight: 44).padding(.horizontal, 16).contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("notification-community-back")
                        AlphaCommunity(token: token, chinese: chinese, language: locale.identifier, accountID: userID,
                                       canShareQuestion: communityAIAllowed, onUnauthorized: onUnauthorized)
                    }
                } label: { Text(t("进入社区", "Open Community")) }
                .buttonStyle(.bordered)
                .padding(.bottom, 24)
            }
        }
    }

    private func communityAIAllowed() -> Bool {
        aiAllowed && UserDefaults.standard.bool(forKey: Alpha0Style.consentKey(userID))
    }

    private func markFriendNotificationRead() async {
        guard !readFriendNotification, case .community = state else { return }
        do {
            let receipt: CommunityReadReceipt = try await AlphaAPI().send(
                "/community/v1/me/notifications/\(route.id)/read", token: token, body: EmptyBody()
            )
            readFriendNotification = receipt.notificationID.lowercased() == route.id && receipt.readAt != nil
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch {
            // A failed acknowledgement leaves the notification unread.
        }
    }

#endif
    private func load() async {
        state = .loading
#if !NURI_PUBLIC
        readFriendNotification = false
#endif
        if route == .nearby {
#if NURI_PUBLIC
            state = .error(t("当前版本不提供附近活动。", "Nearby activities are unavailable in this version."), retry: false)
#else
            state = .nearby(nil)
#endif
            return
        }

        do {
            let detail = try await ownerCheckedNotice()
            try Task.checkCancellation()
            let kind = detail.kind ?? detail.target?.kind ?? ""
            if kind == "local_activity" {
#if NURI_PUBLIC
                state = .details(detail)
#else
                // A current official location card is queried again by
                // the activity screen. An expired target falls back to its
                // account's current activity list.
                let id = detail.localActivityID ?? detail.target?.id
                state = .nearby(id?.range(of: "^[0-9a-f]{32}$", options: .regularExpression) == nil ? nil : id)
                await recordNearbyOpen()
#endif
            } else if kind.hasPrefix("community_") || detail.target?.kind.hasPrefix("community_") == true {
#if NURI_PUBLIC
                throw DestinationError.missing
#else
                let result: CommunityTarget = try await retryOnce {
                    try await AlphaAPI().get("/community/v1/me/notifications/\(route.id)/target", token: token)
                }
                try Task.checkCancellation()
                guard result.notificationID.lowercased() == route.id else { throw AlphaAPIError.invalidResponse }
                guard result.accessible, let target = result.target else { throw DestinationError.missing }
                state = .community(detail, target)
#endif
            } else if !aiAllowed {
                state = .details(detail)
            } else {
                let opened: Opened = try await retryOnce {
                    try await AlphaAPI().send("/notifications/\(route.id)/open", token: token, body: EmptyBody())
                }
                try Task.checkCancellation()
                guard let sessionID = UUID(uuidString: opened.sessionID) else { throw AlphaAPIError.invalidResponse }
                onOpenChat(sessionID.uuidString.lowercased())
            }
        } catch AlphaAPIError.unauthorized {
            guard !Task.isCancelled else { return }
            onUnauthorized()
            onExit()
        } catch is CancellationError {
        } catch DestinationError.missing {
            state = .error(t("这条通知在当前账号下无法打开。", "This notification is unavailable for this account."), retry: false)
        } catch {
            state = .error(t("暂时无法打开这条通知，请重试。", "Could not open this notification. Please try again."), retry: true)
        }
    }

    private func ownerCheckedNotice() async throws -> Notice {
        do {
            let item: Notice = try await retryOnce {
                try await AlphaAPI().get("/notifications/\(route.id)", token: token)
            }
            guard item.id.lowercased() == route.id else { throw AlphaAPIError.invalidResponse }
            return item
        } catch AlphaAPIError.http(404, _) {
            // Older servers may represent a storage failure as 404. Use the
            // authenticated parent's own history to distinguish unavailable
            // events, and never infer content or ownership from the APNs body.
            let response: History = try await AlphaAPI().get("/notifications?limit=100", token: token)
            guard let delivered = response.items.first(where: { $0.id.lowercased() == route.id }) else {
                throw DestinationError.missing
            }
            return Notice(id: delivered.id, kind: delivered.kind, title: delivered.title, content: delivered.body,
                          localActivityID: delivered.localActivityID, target: nil)
        }
    }

#if !NURI_PUBLIC
    private func recordNearbyOpen() async {
        guard route != .nearby else { return }
        // The backend owns the open-source value. Marking this routed activity
        // does not invoke the AI chat endpoint.
        let _: OpenReceipt? = try? await AlphaAPI().send(
            "/notifications/\(route.id)/activity-open", token: token, body: EmptyBody()
        )
    }

#endif
    private func retryOnce<T>(_ request: () async throws -> T) async throws -> T {
        do {
            return try await request()
        } catch let error as AlphaAPIError {
            switch error {
            case .connection, .timeout, .http(404, _), .http(408, _): break
            case .http(let status, _) where status >= 500: break
            default: throw error
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            try Task.checkCancellation()
            return try await request()
        }
    }

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }

    private enum DestinationError: Error { case missing }
    private struct EmptyBody: Encodable {}
    private struct OpenReceipt: Decodable { let ok: Bool }
    private struct Opened: Decodable {
        let sessionID: String
        enum CodingKeys: String, CodingKey { case sessionID = "session_id" }
    }
    private struct History: Decodable { let items: [Delivered] }
    private struct Delivered: Decodable {
        let id: String
        let kind: String?
        let title: String?
        let body: String?
        let localActivityID: String?
        enum CodingKeys: String, CodingKey { case id, kind, title, body; case localActivityID = "local_activity_id" }
    }
    private struct Notice: Decodable {
        let id: String
        let kind: String?
        let title: String?
        let content: String?
        let localActivityID: String?
        let target: Target?
        enum CodingKeys: String, CodingKey {
            case id, kind, title, content, target
            case localActivityID = "local_activity_id"
        }
    }
#if !NURI_PUBLIC
    private struct CommunityTarget: Decodable {
        let notificationID: String
        let accessible: Bool
        let target: Target?
        enum CodingKeys: String, CodingKey { case accessible, target; case notificationID = "notification_id" }
    }
    private struct CommunityReadReceipt: Decodable {
        let notificationID: String
        let readAt: String?
        enum CodingKeys: String, CodingKey { case notificationID = "notification_id", readAt = "read_at" }
    }
#endif
    private struct Target: Decodable {
        let kind: String
        let id: String?
#if !NURI_PUBLIC
        let questionID: String?
        let threadID: String?
        let replyID: String?
        let commentID: String?
        let invitationID: String?
        let conversationID: String?
        let consentRequestID: String?

        var friendRoute: (invitation: String?, conversation: String?, consent: String?)? {
            switch kind {
            case "community_invitation":
                guard let invitationID, let invitation = UUID(uuidString: invitationID) else { return nil }
                return (invitation.uuidString.lowercased(), nil, nil)
            case "community_conversation", "community_ai_consent":
                guard let conversationID, let conversation = UUID(uuidString: conversationID) else { return nil }
                let consent = consentRequestID.flatMap(UUID.init(uuidString:))
                guard consentRequestID == nil || consent != nil else { return nil }
                return (nil, conversation.uuidString.lowercased(), consent?.uuidString.lowercased())
            default: return nil
            }
        }
        enum CodingKeys: String, CodingKey {
            case id, kind
            case questionID = "question_id", threadID = "thread_id", replyID = "reply_id", commentID = "comment_id"
            case invitationID = "invitation_id", conversationID = "conversation_id", consentRequestID = "consent_request_id"
        }
#endif
    }
}

#if !NURI_PUBLIC
@MainActor
struct AlphaPushNearbyActivities: View {
    let activityID: String?
    let token: String
    let languageCode: String
    let aiAllowed: Bool
    let onUnauthorized: () -> Void
    private var chinese: Bool { languageCode.hasPrefix("zh") }
    private var language: String { ForYouLanguage(languageCode).code }
    @State private var eventText = AlphaEventTranslations()
    private var eventRequest: AlphaEventTranslations.Request? {
        .init(token: token, language: language, allowed: aiAllowed, sources: items.compactMap(\.source))
    }
    @State private var items: [Activity] = []
    @State private var error: String?
    @State private var isLoading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isLoading { ProgressView() }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button(chinese ? "重试" : "Try again") { Task { await load() } }
                }
                if items.isEmpty && !isLoading && error == nil {
                    Text(chinese ? "暂无可查看的附近活动。" : "No nearby activities are available.")
                }
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(item.title).font(.headline)
                        if item.eventEnded == true {
                            Text(chinese ? "活动已结束" : "Event ended").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let date = item.startDate { Text(date).font(.subheadline) }
                        if let location = item.locationLabel { Text(location).font(.subheadline) }
                        if let description = eventText.text(item.source, for: eventRequest)?.description ?? item.description ?? item.summary {
                            Text(description).textSelection(.enabled)
                        }
                        if item.verified, let url = item.officialURL {
                            Link(chinese ? "查看活动详情" : "View event details", destination: url)
                        }
                        if item.verified, let url = item.registrationURL {
                            Link(chinese ? "查看报名页面" : "Open registration", destination: url)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Alpha0Style.card, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(chinese ? "附近亲子活动" : "Nearby family activities")
        .task(id: [activityID ?? "", language, token]) { await load() }
        .task(id: eventRequest) { [request = eventRequest] in
            await eventText.load(request) { eventText = $0 }
        }
        .refreshable { await load() }
    }

    private func load() async {
        isLoading = true
        error = nil
        defer { isLoading = false }
        let api = AlphaAPI()
        do {
            if let activityID {
                do {
                    let item: Activity = try await api.get("/feed/local-activities/\(activityID)?locale=\(language)", token: token)
                    guard item.id == activityID else { throw AlphaAPIError.invalidResponse }
                    items = [item]
                    return
                } catch AlphaAPIError.http(404, _) {
                    // The invitation may outlive the individual event.
                }
            }
            let result: Results = try await api.get("/feed/local-activities?locale=\(language)", token: token)
            if result.state == "unavailable" { throw AlphaAPIError.connection }
            items = result.items
        } catch AlphaAPIError.unauthorized {
            onUnauthorized()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct Results: Decodable { let state: String; let items: [Activity] }

    private struct Activity: Identifiable, Decodable {
        let id: String
        let title: String
        let description: String?
        let summary: String?
        let startDate: String?
        let locationLabel: String?
        let verified: Bool
        let sourceURL: String?
        let registrationRequired: Bool?
        let registrationURLString: String?
        let eventEnded: Bool?

        enum CodingKeys: String, CodingKey {
            case id, title, description, summary
            case startDate = "start_date", locationLabel = "location_label"
            case verified = "event_source_verified", sourceURL = "source_url"
            case registrationRequired = "registration_required", registrationURLString = "registration_url"
            case eventEnded = "event_ended"
        }

        var source: AlphaEventTranslations.Source? {
            guard verified, let text = description ?? summary, !text.isEmpty else { return nil }
            return .init(id: id, description: text, notes: nil)
        }
        var officialURL: URL? { validEventURL(sourceURL) }
        var registrationURL: URL? {
            eventEnded != true && registrationRequired == true ? validEventURL(registrationURLString) : nil
        }

        private func validEventURL(_ text: String?) -> URL? {
            guard let text, let parts = URLComponents(string: text),
                  parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
                  parts.user == nil, parts.password == nil,
                  let url = parts.url else { return nil }
            let genericPath = "^/(?:|events?|calendar|programs?|activities?|visit|home|index\\.html)/?$"
            let path = parts.path.isEmpty ? "/" : parts.path
            let hasEventID = parts.queryItems?.contains {
                let key = $0.name.lowercased()
                return ["eventid", "event_id", "eid", "registrationid", "registration_id", "sessionid", "session_id", "id"].contains(key)
                    && $0.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            } ?? false
            return path.range(of: genericPath, options: [.regularExpression, .caseInsensitive]) == nil || hasEventID ? url : nil
        }
    }
}
#endif
