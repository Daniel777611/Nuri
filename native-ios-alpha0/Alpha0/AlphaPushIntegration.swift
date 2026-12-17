import Foundation
import SwiftUI
import MapKit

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

    var key: String {
        [kind, item_id, kind == "learning_card" ? (recommendation_id ?? content_category ?? "") : ""].joined(separator: ":")
    }
    var parameters: [String: String] {
        var result = ["kind": kind, "item_id": item_id]
        result["locale"] = locale
        if kind == "learning_card" {
            result["recommendation_id"] = recommendation_id
            result["content_category"] = content_category
            result["prepared_content_set_id"] = prepared_content_set_id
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
        guard response.persisted, response.item.link.key == request.link.key,
              response.item.revision >= request.revision else { throw AlphaAPIError.invalidResponse }
        return response.item
    }
}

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

struct PushMapCard: View {
    let venue: PushVenue
    let language: String
    @State private var copied = false
    @State private var failed = false
    @State private var attempt = 0
    @State private var region: MKCoordinateRegion?
    private func t(_ en: String, _ zh: String, _ tw: String) -> String {
        language == "en" ? en : language == "zh-TW" ? tw : zh
    }

    var body: some View {
        VStack(spacing: 8) {
            Color.secondary.opacity(0.08).aspectRatio(338.0 / 190, contentMode: .fit)
                .overlay {
                    if let pin = venue.pin, !failed {
                        VenueMap(pin: pin, name: venue.name, failed: $failed, region: $region)
                            .id(attempt)
                            .accessibilityLabel(venue.name)
                    } else {
                        VStack(spacing: 8) {
                            Label(t("Map unavailable", "地图暂不可用", "地圖暫不可用"), systemImage: "map")
                            if failed {
                                Button(t("Try again", "重试", "重試")) { attempt += 1; failed = false }
                                    .frame(minHeight: 44)
                            }
                        }.font(.footnote)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16))
            HStack(alignment: .top) {
                Text(venue.label).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                Spacer()
                Button {
                    UIPasteboard.general.string = venue.label
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 44, height: 44)
                }
                .accessibilityLabel(copied ? t("Copied", "已复制", "已複製") : t("Copy address", "复制地址", "複製地址"))
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    if !Task.isCancelled { copied = false }
                }
            }
        }
    }
}

private struct VenueMap: UIViewRepresentable {
    let pin: CLLocationCoordinate2D
    let name: String
    @Binding var failed: Bool
    @Binding var region: MKCoordinateRegion?
    final class Delegate: NSObject, MKMapViewDelegate {
        let parent: VenueMap
        init(_ parent: VenueMap) { self.parent = parent }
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
