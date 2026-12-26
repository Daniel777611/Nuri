import Foundation
import SwiftUI
import MapKit

#if NURI_PUBLIC
import AVFoundation

/// Beta and Pro do not expose Alpha's remote narrator. Never relay speech to another channel.
@MainActor
enum AlphaLocalSpeech {
    static func utterance(_ text: String, locale: String, voice: AlphaVoice) throws -> AVSpeechUtterance {
        let language = locale == "en" ? "en-US" : locale.replacingOccurrences(of: "_", with: "-")
        let available = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
            .sorted {
                if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
                return $0.identifier < $1.identifier
            }
        let selected = available.first { $0.gender == voice.deviceGender } ?? available.first
        guard !text.isEmpty, let installed = selected ?? AVSpeechSynthesisVoice(language: language) else {
            throw AlphaAPIError.invalidResponse
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = installed
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.93
        utterance.pitchMultiplier = 1.00
        return utterance
    }

    static func speak(_ text: String, locale: String, voice: AlphaVoice) async throws {
        try Task.checkCancellation()
        let line = try utterance(text, locale: locale, voice: voice)
        let speaker = AVSpeechSynthesizer()
        // Give iOS ownership of the audio session. A cancelled preview must not
        // deactivate the recording session or the next preview selected by the user.
        speaker.usesApplicationAudioSession = false
        defer { speaker.stopSpeaking(at: .immediate) }
        speaker.speak(line)
        repeat { try await Task.sleep(nanoseconds: 80_000_000) } while speaker.isSpeaking
    }
}
#endif

// A bookmark key survives revisions. Media, evidence and conversations do not.
// Legacy cards can omit both values. Never downgrade a partial or conflicting pair.
struct PushEdition: Codable, Hashable, Sendable {
    let id: String
    let version: String

    init?(_ id: String?, _ version: String?) {
        guard let id, let version, [id, version].allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 256 && !$0.contains(where: { $0.isWhitespace || $0.isNewline })
        }) else { return nil }
        self.id = id
        self.version = version
    }

    var cacheKey: String { "\(id.utf8.count):\(id)\(version.utf8.count):\(version)" }
}

// The server resolves content by identity. Article text and user IDs are never
// accepted as branch context or as recommendation metadata from the client.
struct PushContentLink: Codable, Sendable {
    let kind: String
    let item_id: String
    var recommendation_id: String?
    var content_category: String?
    var prepared_content_set_id: String?
    var locale: String?
    var feed_request_id: String?
    var template: String?
    var content_id: String?
    var content_version: String?
    var edition: PushEdition? { PushEdition(content_id, content_version) }
    var validEdition: Bool { (content_id == nil && content_version == nil) || edition != nil }

    func accepts(_ resolved: PushContentLink) -> Bool {
        guard validEdition, resolved.validEdition, key == resolved.key,
              edition == nil || edition == resolved.edition else { return false }
        if kind == "learning_card" {
            guard prepared_content_set_id == resolved.prepared_content_set_id,
                  recommendation_id == resolved.recommendation_id,
                  content_category == resolved.content_category else { return false }
        }
        return template == nil || resolved.template == nil || template == resolved.template
    }

    var key: String {
        [kind, item_id, kind == "learning_card" ? (recommendation_id ?? content_category ?? "") : ""].joined(separator: ":")
    }
#if NURI_PUBLIC
    var mainChatCardID: String? {
        guard item_id.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil else { return nil }
        switch kind {
        case "daily_post": return "dailypost:" + item_id
        case "daily_video": return "dailyvideo:" + item_id
        case "learning_card": return item_id
        default: return nil
        }
    }
#endif

    var parameters: [String: String] {
        var result = ["kind": kind, "item_id": item_id]
        result["locale"] = locale
        if kind == "learning_card" {
            result["recommendation_id"] = recommendation_id
            result["content_category"] = content_category
            if let set = prepared_content_set_id, !set.isEmpty {
                result["prepared_content_set_id"] = set
            }
        }
        return result
    }
}

struct PushFeedbackRecord: Decodable, Sendable {
    let link: PushContentLink
    let title: String?
    let saved: Bool
    let disliked: Bool
    let revision: Int
    let reasons: Set<String>
    enum CodingKeys: String, CodingKey { case saved, disliked, revision, title, reason_ids }
    init(from decoder: Decoder) throws {
        link = try PushContentLink(from: decoder)
        let parts = try decoder.container(keyedBy: CodingKeys.self)
        saved = try parts.decode(Bool.self, forKey: .saved)
        disliked = try parts.decode(Bool.self, forKey: .disliked)
        revision = try parts.decode(Int.self, forKey: .revision)
        title = try parts.decodeIfPresent(String.self, forKey: .title)
        reasons = try parts.decodeIfPresent(Set<String>.self, forKey: .reason_ids) ?? []
    }
}

struct PushFeedbackRequest: Encodable, Sendable {
    let link: PushContentLink
    let action: String
    let revision: Int
    let reasons: Set<String>?
    let event = UUID()
    enum CodingKeys: String, CodingKey { case action, expected_revision, reason_ids, client_event_id }

    func accepts(_ item: PushFeedbackRecord) -> Bool {
        guard item.revision >= revision, item.link.validEdition, link.key == item.link.key else { return false }
        // Removal and reason changes target the saved row, including an
        // older revision. They never authorize displaying a newer edition.
        switch action {
        case "unsave", "undo_dislike", "set_reasons":
            guard link.content_id == nil || link.content_id == item.link.content_id else { return false }
            if action == "unsave" { return !item.saved }
            if action == "undo_dislike" { return !item.disliked }
            return item.disliked && item.reasons == (reasons ?? [])
        case "save": return item.saved && link.accepts(item.link)
        case "dislike": return item.disliked && link.accepts(item.link)
        default: return false
        }
    }

    func encode(to encoder: Encoder) throws {
        var context = link.parameters
        if let value = link.feed_request_id, UUID(uuidString: value) != nil, link.kind == "learning_card" {
            context["feed_request_id"] = value
        }
        try context.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(action, forKey: .action)
        try fields.encode(revision, forKey: .expected_revision)
        try fields.encodeIfPresent(reasons?.sorted(), forKey: .reason_ids)
        try fields.encode(event.uuidString.lowercased(), forKey: .client_event_id)
    }
}

#if !NURI_PUBLIC
struct PushFeedbackClient {
    let token: String
    func all() async throws -> [PushFeedbackRecord] {
        struct Page: Decodable { let items: [PushFeedbackRecord]; let has_more: Bool }
        var records = [PushFeedbackRecord]()
        while true {
            let path = "/push/feedback?include_cleared=true&limit=100&offset=\(records.count)"
            let page: Page = try await AlphaAPI().get(path, token: token)
            try Task.checkCancellation()
            records += page.items
            if !page.has_more { return records }
            guard !page.items.isEmpty, records.count < 10000 else { throw AlphaAPIError.invalidResponse }
        }
    }

    func submit(_ request: PushFeedbackRequest) async throws -> PushFeedbackRecord {
        struct Result: Decodable { let item: PushFeedbackRecord; let persisted: Bool }
        let response: Result = try await AlphaAPI().send("/push/feedback", token: token, body: request)
        guard response.persisted, request.accepts(response.item) else { throw AlphaAPIError.invalidResponse }
        return response.item
    }
}

#endif
struct PushVenue: Decodable, Sendable {
    struct Point: Decodable, Sendable {
        let latitude, longitude: Double
        let coordinateSystem: String
    }
    let id, name, address: String
    var detail: String?
    var coordinate: Point?
    var coordinateSource: String?
    var isMock: Bool?

    var label: String {
        [name, address, detail].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    var pin: CLLocationCoordinate2D? {
        guard isMock != true, !id.isEmpty, !address.isEmpty, !name.isEmpty,
              let source = coordinateSource?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !["", "mock", "unknown", "unverified"].contains(source),
              let point = coordinate, point.coordinateSystem == "WGS84",
              point.latitude.isFinite, point.longitude.isFinite,
              point.latitude != 0 || point.longitude != 0 else { return nil }
        let value = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
        return CLLocationCoordinate2DIsValid(value) ? value : nil
    }
}

// The local-events feed verifies the venue's published street address. Its
// location.coordinate is optional. Resolve only the public address, never a
// user location, room number, venue-name search, or an unverified raw pin.
private extension PushVenue {
    var addressQuery: String? {
        guard isMock != true, !id.isEmpty, !name.isEmpty else { return nil }
        let query = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (8...360).contains(query.count), query.first?.isNumber == true,
              query.contains(","), query.contains(where: { $0.isLetter }) else { return nil }
        return query
    }

    var mapIdentity: String {
        [id, name, address, pin.map { "\($0.latitude),\($0.longitude)" } ?? "", String(isMock == true)]
            .joined(separator: "\u{1f}")
    }
}

@MainActor
private enum VenueAddressResolver {
    // Session only. A return to the article, keyboard changes, scrolling and
    // presentation of sheets should not cause another address lookup.
    private static let cache: NSCache<NSString, CLLocation> = {
        let cache = NSCache<NSString, CLLocation>()
        cache.countLimit = 40
        return cache
    }()

    static func resolve(_ address: String) async throws -> CLLocationCoordinate2D? {
        let key = address as NSString
        if let cached = cache.object(forKey: key) { return cached.coordinate }
        let locale = Locale(identifier: "en_US")
        let candidates: [(String, CLLocationCoordinate2D)]
        if #available(iOS 26, *) {
            guard let request = MKGeocodingRequest(addressString: address) else { return nil }
            request.preferredLocale = locale
            let items = try await request.mapItems
            candidates = items.compactMap { item in
                guard let label = item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true)
                       ?? item.address?.fullAddress else { return nil }
                return (label, item.location.coordinate)
            }
        } else {
            let places = try await CLGeocoder().geocodeAddressString(address, in: nil, preferredLocale: locale)
            candidates = places.compactMap { place in
                guard let location = place.location, let street = place.thoroughfare, let number = place.subThoroughfare,
                      let city = place.locality, let state = place.administrativeArea else { return nil }
                return ([number, street, city, state, place.postalCode ?? ""].joined(separator: " "), location.coordinate)
            }
        }
        try Task.checkCancellation()
        guard let point = match(address, candidates) else { return nil }
        cache.setObject(CLLocation(latitude: point.latitude, longitude: point.longitude), forKey: key)
        return point
    }

    // Reject ambiguous, street-only and city-centre results. In particular,
    // Apple may abbreviate the street type or extend a five-digit ZIP.
    static func match(_ address: String, _ candidates: [(String, CLLocationCoordinate2D)]) -> CLLocationCoordinate2D? {
        let expected = parts(address)
        guard expected.count >= 4, expected.first?.first?.isNumber == true else { return nil }
        let matches = candidates.filter { label, point in
            guard CLLocationCoordinate2DIsValid(point), point.latitude != 0 || point.longitude != 0 else { return false }
            let actual = parts(label)
            return actual == expected || (actual.last?.count == 5 && actual.last?.allSatisfy(\.isNumber) == true
                                        && actual.dropLast().elementsEqual(expected))
        }
        return matches.count == 1 ? matches[0].1 : nil
    }

    private static func parts(_ text: String) -> [String] {
        let suffixes = ["road":"rd", "avenue":"ave", "street":"st", "drive":"dr", "boulevard":"blvd",
                        "lane":"ln", "highway":"hwy", "parkway":"pkwy", "place":"pl", "court":"ct",
                        "north":"n", "south":"s", "east":"e", "west":"w"]
        let folded = text.lowercased().folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: #"\b([0-9]{5})-[0-9]{4}\b"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\b(united states( of america)?|usa|us)\s*$"#, with: "", options: .regularExpression)
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.map { suffixes[$0] ?? $0 }
    }
}

// Route to the published venue, never to the centre of a panned map or to
// the room description. The selected provider supplies the user's origin.
private enum VenueDirections {
    case apple, google

    func url(for venue: PushVenue) -> URL? {
        guard venue.isMock != true, !venue.id.isEmpty else { return nil }
        let destination: String
        if let pin = venue.pin {
            destination = "\(pin.latitude),\(pin.longitude)"
        } else {
            let address = venue.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty, address.count <= 360, !address.contains("://") else { return nil }
            destination = address
        }

        var link = URLComponents()
        link.scheme = "https"
        switch self {
        case .apple:
            link.host = "maps.apple.com"
            if #available(iOS 18.4, *) {
                link.path = "/directions"
                link.queryItems = [URLQueryItem(name: "destination", value: destination)]
            } else {
                link.path = "/"
                link.queryItems = [URLQueryItem(name: "daddr", value: destination)]
            }
        case .google:
            link.host = "www.google.com"
            link.path = "/maps/dir/"
            // Open the route overview. Starting turn-by-turn guidance is the user's choice.
            link.queryItems = [URLQueryItem(name: "api", value: "1"),
                               URLQueryItem(name: "destination", value: destination)]
        }
        // Keep literal plus signs in addresses and Google Plus Codes.
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return link.url
    }
}

struct PushMapCard: View {
    let venue: PushVenue
    let language: String
    @Environment(\.openURL) private var openURL
    @State private var choosingMap = false
    @State private var openFailed = false
    @State private var copied = false
    @State private var copyCount = 0

    private static let copyArtwork: UIImage = {
        if let url = Bundle.main.url(forResource: "u6-address-copy@3x", withExtension: "png"),
           let data = try? Data(contentsOf: url), let image = UIImage(data: data, scale: 3) {
            return image.withRenderingMode(.alwaysOriginal)
        }
        return UIImage(systemName: "doc.on.doc") ?? UIImage()
    }()

    private func t(_ en: String, _ zh: String, _ tw: String) -> String {
        language == "en" ? en : language == "zh-TW" ? tw : zh
    }

    private var copiedLabel: String { t("Address copied", "地址已复制", "地址已複製") }
    private var directionsTitle: String { t("Get directions", "选择导航地图", "選擇導航地圖") }
    private var appleLabel: String { t("Apple Maps", "苹果地图", "Apple 地圖") }
    private var googleLabel: String { t("Google Maps", "Google 地图", "Google 地圖") }
    private var cancelLabel: String { t("Cancel", "取消", "取消") }
    private var canNavigate: Bool { VenueDirections.apple.url(for: venue) != nil }

    private func chooseMap() {
        guard canNavigate else { return }
        copied = false
        choosingMap = true
    }

    private func navigate(_ provider: VenueDirections) {
        choosingMap = false
        guard let url = provider.url(for: venue) else { openFailed = true; return }
        openURL(url) { accepted in
            if !accepted { openFailed = true }
        }
    }

    @ViewBuilder private var directionsButtons: some View {
        Button(appleLabel) { navigate(.apple) }.accessibilityIdentifier("u6.apple-maps")
        Button(googleLabel) { navigate(.google) }.accessibilityIdentifier("u6.google-maps")
    }

    var body: some View {
        Group {
            if #available(iOS 16, *) {
                card.sheet(isPresented: $choosingMap) {
                    VenueDirectionsSheet(title: directionsTitle, destination: venue.name,
                                         cancel: cancelLabel, actions: { directionsButtons })
                }
            } else {
                card.confirmationDialog(directionsTitle, isPresented: $choosingMap, titleVisibility: .visible) {
                    directionsButtons
                    Button(cancelLabel, role: .cancel) { choosingMap = false }
                } message: { Text(venue.name) }
            }
        }
        .alert(t("Couldn’t open the map", "无法打开地图", "無法打開地圖"), isPresented: $openFailed) {
            Button(t("Choose another map", "重新选择地图", "重新選擇地圖"), action: chooseMap)
            Button(cancelLabel, role: .cancel) {}
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color(red: 0.941, green: 0.941, blue: 0.910).aspectRatio(338.0 / 190, contentMode: .fit)
                .overlay {
                    ResolvedVenueMap(venue: venue, t: t, navigate: canNavigate ? chooseMap : nil)
                        .id(venue.mapIdentity)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .accessibilityIdentifier("u6.location-map")
                .overlay {
                    if copied {
                        // Center the transient label clear of the Apple Maps attribution.
                        Text(copiedLabel).font(NuriTheme.font(14))
                            .padding(.horizontal, 20).frame(height: 44)
                            .background(.regularMaterial, in: Capsule())
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            HStack(alignment: .top, spacing: 12) {
                Button(action: chooseMap) {
                    Text(venue.label).font(NuriTheme.font(14)).lineSpacing(NuriMetrics.captionLineSpacing)
                        .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: NuriMetrics.hitSize, alignment: .topLeading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StableButtonStyle()).disabled(!canNavigate)
                .accessibilityHint(directionsTitle)
                .accessibilityIdentifier("u6.navigate-address")
                Button {
                    UIPasteboard.general.string = [venue.address, venue.name, venue.detail]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }.joined(separator: "\n")
                    copied = true
                    copyCount += 1
                    UIAccessibility.post(notification: .announcement, argument: copiedLabel)
                } label: {
                    Image(uiImage: Self.copyArtwork).resizable().frame(width: 15, height: 15)
                        .frame(width: NuriMetrics.hitSize, height: NuriMetrics.hitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(StableButtonStyle())
                .accessibilityLabel(t("Copy address", "复制地址", "複製地址"))
                .accessibilityHint(t("Copy street address and venue", "复制街道地址及场地名称", "複製街道地址及場地名稱"))
                .accessibilityIdentifier("u6.copy-address")
            }
        }
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            copied = false
        }
        .onDisappear { copied = false }
    }
}

@available(iOS 16, *)
private struct VenueDirectionsSheet<Actions: View>: View {
    let title: String
    let destination: String
    let cancel: String
    @ViewBuilder let actions: () -> Actions
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .body) private var compactHeight: CGFloat = 226

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Text(title).font(NuriTheme.font(18, bold: true)).accessibilityAddTraits(.isHeader)
                Text(destination).font(NuriTheme.font(14)).foregroundColor(NuriTheme.secondary)
                    .lineLimit(1).padding(.top, 4).padding(.bottom, 12)
                actions().buttonStyle(DirectionActionStyle())
                Button(cancel, role: .cancel) { dismiss() }
                    .buttonStyle(DirectionActionStyle()).foregroundColor(NuriTheme.secondary)
                    .accessibilityIdentifier("u6.cancel-navigation")
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20).padding(.top, 24)
        }
        .foregroundColor(NuriTheme.ink)
        .background(Color(red: 1, green: 0.98, blue: 0.95).ignoresSafeArea())
        .presentationDetents([.height(max(226, compactHeight)), .large])
        .presentationDragIndicator(.visible)
    }

    private struct DirectionActionStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.font(NuriTheme.font(17))
                .foregroundColor(configuration.role == .cancel ? NuriTheme.secondary : NuriTheme.accent)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
                .background(NuriTheme.accent.opacity(configuration.isPressed ? 0.09 : 0), in: Capsule())
        }
    }
}

private struct ResolvedVenueMap: View {
    let venue: PushVenue
    let t: (String, String, String) -> String
    let navigate: (() -> Void)?
    @State private var resolved: CLLocationCoordinate2D?
    @State private var failed = false
    @State private var attempt = 0
    @State private var region: MKCoordinateRegion?

    var body: some View {
        Group {
            if failed {
                VStack(spacing: 8) {
                    Button { navigate?() } label: {
                        Label(t("Map unavailable", "地图暂不可用", "地圖暫不可用"), systemImage: "map")
                            .frame(maxWidth: .infinity, minHeight: NuriMetrics.hitSize)
                    }.buttonStyle(StableButtonStyle()).disabled(navigate == nil)
                    HStack(spacing: 20) {
                        Button(t("Try again", "重试", "重試")) {
                            failed = false
                            attempt += 1
                        }.frame(minHeight: NuriMetrics.hitSize)
                        if let navigate {
                            Button(t("Get directions", "导航", "導航"), action: navigate)
                                .frame(minHeight: NuriMetrics.hitSize)
                        }
                    }.buttonStyle(StableButtonStyle())
                }.font(NuriTheme.font(14))
            } else if let pin = venue.pin ?? resolved {
                VenueMap(pin: pin, name: venue.name, navigate: navigate, failed: $failed, region: $region)
                    .id(attempt)
                    .accessibilityLabel(venue.name)
            } else {
                Button { navigate?() } label: {
                    ProgressView().tint(NuriTheme.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }.buttonStyle(StableButtonStyle()).disabled(navigate == nil)
                    .accessibilityLabel(t("Get directions", "导航", "導航"))
            }
        }
        .task(id: attempt) {
            guard venue.pin == nil, resolved == nil, !failed else { return }
            guard let query = venue.addressQuery else { failed = true; return }
            let result = try? await VenueAddressResolver.resolve(query)
            guard !Task.isCancelled else { return }
            resolved = result
            failed = result == nil
        }
    }
}

private struct VenueMap: UIViewRepresentable {
    let pin: CLLocationCoordinate2D
    let name: String
    let navigate: (() -> Void)?
    @Binding var failed: Bool
    @Binding var region: MKCoordinateRegion?
    final class Delegate: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        let parent: VenueMap
        init(_ parent: VenueMap) { self.parent = parent }
        @objc func tapped() { parent.navigate?() }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Keep MapKit controls (including attribution) independent of navigation.
            var view = touch.view
            while let child = view, child !== gestureRecognizer.view {
                if child is UIControl { return false }
                view = child.superview
            }
            return true
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            (other as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 0 > 1
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            (other as? UITapGestureRecognizer)?.numberOfTapsRequired == 1
        }
        func mapViewDidFailLoadingMap(_ mapView: MKMapView, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { parent.failed = true }
        }
        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            parent.region = mapView.region
        }
    }
    func makeCoordinator() -> Delegate { Delegate(self) }
    func makeUIView(context: Context) -> MKMapView {
        let view = MKMapView()
        view.showsUserLocation = false
        view.isScrollEnabled = true
        view.isZoomEnabled = true
        view.isRotateEnabled = false
        view.isPitchEnabled = false
        if navigate != nil {
            let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Delegate.tapped))
            tap.cancelsTouchesInView = false
            tap.delegate = context.coordinator
            view.addGestureRecognizer(tap)
        }
        let mark = MKPointAnnotation()
        mark.coordinate = pin
        mark.title = name
        view.addAnnotation(mark)
        view.setRegion(region ?? MKCoordinateRegion(center: pin, latitudinalMeters: 750, longitudinalMeters: 750), animated: false)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ map: MKMapView, context: Context) {}
    static func dismantleUIView(_ map: MKMapView, coordinator: Delegate) { map.delegate = nil }
}
