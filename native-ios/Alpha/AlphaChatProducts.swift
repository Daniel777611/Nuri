#if !NURI_PUBLIC
import Foundation
import ImageIO
import SwiftUI

// The intent decision belongs to the backend. Never persist this permission
// in the retry outbox. A restored draft needs a new, account-scoped check.
struct AlphaProductPrivacy: Decodable {
    let allow_history_training: Bool
    let allow_external_content_research: Bool

    var permitsResearch: Bool { allow_history_training && allow_external_content_research }
}

struct AlphaProductOffer: Decodable {
    let title: String
    let retailer: String
    let destination: URL?
    // Keep the original URL for matching legacy Markdown, even for a local photo.
    let thumbnail: URL?
    let catalogImage: String?
    var remoteThumbnail: URL? { catalogImage == nil ? thumbnail : nil }
    let price: String?
    let availability: String?

    enum Key: String, CodingKey { case title, retailer, url, image_url, price_amount, currency, availability }

    init(from decoder: Decoder) throws {
        // A malformed row must not discard the other offers or the reply.
        let row = try? decoder.container(keyedBy: Key.self)
        func string(_ key: Key) -> String? { try? row?.decode(String.self, forKey: key) }
        func label(_ key: Key) -> String {
            let value = string(key) ?? ""
            return value.components(separatedBy: .controlCharacters).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        title = label(.title)
        retailer = label(.retailer)
        availability = string(.availability)
        let link = AlphaProductURL.listing(string(.url))
        destination = link
        catalogImage = link.flatMap(AlphaProductURL.catalogImage)
        thumbnail = link.flatMap { AlphaProductURL.image(string(.image_url), for: $0) }
        let amount = string(.price_amount) ?? (try? row?.decode(Decimal.self, forKey: .price_amount))
            .map { NSDecimalNumber(decimal: $0).stringValue }
        if let amount, let currency = string(.currency),
           ["AUD","CAD","CHF","CNY","EUR","GBP","HKD","INR","JPY","KRW","MXN","MYR","NZD","SGD","TWD","USD","ZAR"].contains(currency),
           amount.range(of: #"^[0-9]{1,12}(?:\.[0-9]{1,6})?$"#, options: .regularExpression) != nil {
            let fraction = amount.split(separator: ".").dropFirst().first?.count ?? 0
            let suffix = ["JPY", "KRW"].contains(currency) ? "" : (fraction == 0 ? ".00" : fraction == 1 ? "0" : "")
            price = "\(currency) \(amount)\(suffix)"
        } else {
            price = nil
        }
    }
}

// Keep hosts and listing paths in sync with product_comparison.py.
// Remote titles, URLs, image hosts and query strings are untrusted.
enum AlphaProductURL {
    private static let amazon = #"/(?:[a-z0-9_%.-]+/)?(?:dp|gp/product)/[a-z0-9]{10}/?"#
    private static let listings: [String:String] = [
        "amazon.com": amazon, "amazon.ca": amazon, "amazon.co.uk": amazon, "amazon.de": amazon,
        "amazon.fr": amazon, "amazon.co.jp": amazon, "amazon.com.au": amazon,
        "walmart.com": #"/ip/(?:[^/]+/)?[0-9]+/?"#,
        "walmart.ca": #"/en/ip/(?:[^/]+/)?[a-z0-9]+/?"#,
        "target.com": #"/p/(?:[^/]+/)?-/A-[0-9]+/?"#,
        "barnesandnoble.com": #"/w/[^/]+/[0-9]+/?"#,
        "bookshop.org": #"/p/books/[^/]+(?:/[0-9a-z]{6,32})?/?"#,
        "rei.com": #"/product/[0-9]+/[^/]+/?"#,
        "lego.com": #"/[a-z]{2}-[a-z]{2}/product/[^/]+-[0-9]+/?"#,
        "ikea.com": #"/[a-z]{2}/[a-z]{2}/p/[^/]+-[a-z0-9]+/?"#,
        "lakeshorelearning.com": #"/products/(?:[^/]+/){1,7}p/[^/]+/?"#,
        "walgreens.com": #"/store/c/(?:[^/]+/){1,4}ID=[a-z0-9]+-product/?"#,
        "cvs.com": #"/shop/[^/]+-prodid-[a-z0-9]+/?"#,
        "iherb.com": #"/(?:pr|r)/[^/]+/[0-9]+/?"#
    ]
    private static let imageHosts: Set<String> = [
        "m.media-amazon.com", "images-na.ssl-images-amazon.com", "images.amazon.com",
        "i5.walmartimages.com", "i5.walmartimages.ca", "target.scene7.com",
        "prodimage.images-bn.com", "images.booksense.com", "images-us.bookshop.org",
        "www.rei.com", "rei.com", "www.lego.com", "www.ikea.com", "www.lakeshorelearning.com",
        "www.walgreens.com", "pics.walgreens.com", "www.cvs.com", "s3.images-iherb.com",
        "cloudinary.images-iherb.com", "images.iherb.com"
    ]

    private static func checked(_ value: String?) -> URLComponents? {
        guard let value, value.utf8.count <= 2048,
              value.range(of: #"[\x00-\x20\x7f\\]"#, options: .regularExpression) == nil,
              let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil, parts.port == nil,
              value.lowercased().hasPrefix("https://\(host)/"),
              parts.percentEncodedPath.range(of: #"(?i)%(?:2f|5c|25|0[0-9a-f]|7f)"#, options: .regularExpression) == nil,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return parts
    }

    static func listing(_ raw: String?) -> URL? {
        guard var parts = checked(raw), let host = parts.host?.lowercased() else { return nil }
        let store = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        guard let path = listings[store],
              parts.percentEncodedPath.range(of: "^" + path + "$", options: [.regularExpression, .caseInsensitive]) != nil
        else { return nil }
        let editions = parts.queryItems?.filter { $0.name == "ean" } ?? []
        parts.query = nil
        parts.fragment = nil
        if ["bookshop.org", "barnesandnoble.com"].contains(store), !editions.isEmpty {
            guard editions.count == 1, let ean = editions.first?.value,
                  ean.range(of: #"^[0-9]{13}$"#, options: .regularExpression) != nil else { return nil }
            parts.queryItems = editions
        }
        return parts.url
    }

    // Input is a validated listing, never a title or an image supplied by a model.
    // Retailer IDs survive URL slug changes. Book editions must also match the EAN.
    static func catalogImage(for listing: URL) -> String? {
        guard let host = listing.host?.lowercased() else { return nil }
        let store = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let id = listing.lastPathComponent
        switch store {
        case "walmart.com":
            switch id {
            case "1267364180": return "AlphaProductToddlerooGate"
            case "19180505460": return "AlphaProductRegaloGate"
            default: return nil
            }
        case "target.com":
            switch id.uppercased() {
            case "A-53401107": return "AlphaProductAnimalCars"
            case "A-94748553": return "AlphaProductChatterPhone"
            default: return nil
            }
        case "ikea.com":
            guard listing.path.hasPrefix("/us/en/p/") else { return nil }
            switch id.split(separator: "-").last {
            case "70513884": return "AlphaProductNestingCups"
            case "00513892": return "AlphaProductStackingRings"
            default: return nil
            }
        case "barnesandnoble.com":
            switch (id, listing.query) {
            case ("1111944184", "ean=9780805047905"): return "AlphaProductBrownBear"
            case ("1003267843", "ean=9781416947370"): return "AlphaProductDearZoo"
            case ("1100469008", "ean=9780399240461"): return "AlphaProductWheresSpot"
            case ("1105127857", "ean=9780694003617"): return "AlphaProductGoodnightMoon"
            default: return nil
            }
        default: return nil
        }
    }

    static func image(_ raw: String?, for listing: URL) -> URL? {
        guard let parts = checked(raw), let host = parts.host?.lowercased(), parts.fragment == nil else { return nil }
        let bookImage = ["barnesandnoble.com", "www.barnesandnoble.com"].contains(listing.host?.lowercased() ?? "")
            && host == "cdn.shopify.com" && parts.path.hasPrefix("/s/files/1/0674/5433/7265/files/")
        guard imageHosts.contains(host) || bookImage,
              parts.path.range(of: #"(?i)(^|[/_.-])(logo|favicon|avatar|placeholder)([/_.-]|$)"#, options: .regularExpression) == nil,
              parts.queryItems?.contains(where: {
                  $0.name.range(of: #"(?i)token|password|signature|api[_-]?key|authorization"#, options: .regularExpression) != nil
              }) != true else { return nil }
        return parts.url
    }
}

struct AlphaProductComparison: Decodable {
    let status: String
    let offers: [AlphaProductOffer]
    let checkedAt: Date?
    let bestPriceURL: URL?
    let isMedication: Bool

    private enum Key: String, CodingKey {
        case status, offers, checked_at, best_price_url, is_medication
    }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: Key.self)
        let status = try data.decode(String.self, forKey: .status)
        guard let comparison = Self(
            status: status, rows: try? data.decode([AlphaProductOffer].self, forKey: .offers),
            checkedAt: try? data.decode(String.self, forKey: .checked_at),
            bestPriceURL: try? data.decode(String.self, forKey: .best_price_url),
            isMedication: try? data.decode(Bool.self, forKey: .is_medication)
        ) else {
            throw DecodingError.dataCorruptedError(forKey: .status, in: data, debugDescription: "Unknown product status")
        }
        self = comparison
    }

    init?(status: String?, rows: [AlphaProductOffer]?, checkedAt: String? = nil,
          bestPriceURL: String? = nil, isMedication: Bool? = nil) {
        guard let status, ["ready", "links_only", "no_results", "unavailable"].contains(status) else { return nil }
        self.status = status
        self.isMedication = isMedication == true
        var seen = Set<URL>()
        var visible: [AlphaProductOffer] = []
        if status == "ready" || status == "links_only" {
            for row in rows ?? [] where !row.title.isEmpty {
                if let url = row.destination, !seen.insert(url).inserted { continue }
                visible.append(row)
                if visible.count == 6 { break }
            }
        }
        offers = visible
        // Historical prices keep their original observation time, never today's date.
        self.checkedAt = checkedAt.flatMap { value in
            let parser = ISO8601DateFormatter()
            if value.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
            return parser.date(from: value)
        }
        // Only the server knows whether the listings are for the same edition/model.
        self.bestPriceURL = AlphaProductURL.listing(bestPriceURL).flatMap { url in
            status == "ready" && visible.contains {
                $0.destination == url && $0.price != nil && $0.availability == "in_stock"
            } ? url : nil
        }
    }

    // Older clients receive a Markdown copy of the catalog alongside the transition.
    // Remove only entire matching blocks represented by a visible, validated card.
    func replyText(_ original: String?) -> String? {
        guard let original, !offers.isEmpty, original.contains("](") else { return original }
        var duplicates = Set<String>()
        for offer in offers {
            guard let page = offer.destination else { continue }
            let name = offer.title.filter { !"[]\\".contains($0) }
            for (label, photo) in [("商品页", "查看图片"), ("商品頁", "查看圖片"), ("Product", "Photo")] {
                let block = "\(name)\n[\(label)](\(page.absoluteString))"
                duplicates.insert(block)
                if let image = offer.thumbnail {
                    duplicates.insert(block + " · [\(photo)](\(image.absoluteString))")
                }
            }
        }
        let parts = original.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        let kept = parts.filter { !duplicates.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard kept.count < parts.count else { return original }
        return kept.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct AlphaProductCards: View {
    let comparison: AlphaProductComparison
    let language: String
    let allowRemoteThumbnails: Bool
    let viewportWidth: CGFloat

    private var width: CGFloat { min(220, max(128, (viewportWidth * 0.49).rounded())) }
    private let ink = Color(red: 0.29, green: 0.27, blue: 0.30)
    private let muted = Color(red: 0.44, green: 0.42, blue: 0.46)
    private let paper = Color(red: 1, green: 0.976, blue: 0.961).opacity(0.9)

    private func t(_ en: String, _ cn: String, _ tw: String) -> String {
        localizedChatCopy(language, en, cn, tw)
    }

    private var hasPrices: Bool {
        comparison.status == "ready" && comparison.offers.contains { $0.price != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(hasPrices ? t("Retailer prices", "商家价格", "商家價格") : t("Product links", "商品链接", "商品連結"))
                .font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let date = comparison.checkedAt {
                let stamp = date.formatted(.dateTime.year().month().day().hour().minute()
                    .locale(Locale(identifier: language)))
                Text(verbatim: t("Checked ", "查询于 ", "查詢於 ") + stamp).foregroundStyle(muted)
            }
            if #available(iOS 17, *) {
                ScrollView(.horizontal, showsIndicators: false) {
                    tiles.scrollTargetLayout()
                }.scrollTargetBehavior(.viewAligned)
            } else {
                ScrollView(.horizontal, showsIndicators: false) { tiles }
            }
            VStack(alignment: .leading, spacing: 3) {
                if hasPrices {
                    Text(t("Shipping, tax and discounts can change the total. Confirm at checkout.",
                           "运费、税费及折扣会影响总价，请在结账前确认。", "運費、稅費及折扣會影響總價，請在結帳前確認。"))
                }
                if comparison.isMedication {
                    Text(t("Price comparison only. Ask a pharmacist about suitability.",
                           "仅供比价。是否适用，请咨询药师。", "僅供比價。是否適用，請諮詢藥師。"))
                }
            }
            .foregroundStyle(muted).padding(.horizontal, 2).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12)).foregroundStyle(ink).padding(.top, 6)
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(comparison.offers.enumerated()), id: \.offset) { _, offer in
                if let url = offer.destination {
                    Link(destination: url) { tile(offer) }
                        .buttonStyle(.plain).accessibilityIdentifier("product.link")
                        .overlay(alignment: .top) {
                            // Keep the original explicit photo link without an automatic
                            // network request when external research is disabled.
                            if !allowRemoteThumbnails, let image = offer.remoteThumbnail {
                                Link(destination: image) {
                                    Text(t("View photo", "查看图片", "查看圖片"))
                                        .foregroundStyle(Alpha0Style.plum).frame(minHeight: 44)
                                }
                                .buttonStyle(.plain).frame(height: width * 0.72, alignment: .bottom)
                            }
                        }
                } else {
                    tile(offer).accessibilityIdentifier("product.unlinked")
                }
            }
        }.padding(.vertical, 2)
    }

    private func tile(_ offer: AlphaProductOffer) -> some View {
        let price = comparison.status == "ready" ? offer.price : nil
        let best = comparison.bestPriceURL != nil && comparison.bestPriceURL == offer.destination
        return VStack(alignment: .leading, spacing: 0) {
            ZStack {
                paper
                if let asset = offer.catalogImage {
                    Image(decorative: asset).resizable().scaledToFit()
                        .accessibilityIdentifier("product.catalog.photo")
                } else if allowRemoteThumbnails, let url = offer.remoteThumbnail {
                    AlphaProductThumbnail(url: url).id(url)
                } else {
                    AlphaProductPlaceholder()
                }
            }
            .frame(width: width, height: (width * 0.72).rounded())
            .overlay(alignment: .topLeading) {
                Text(t("Product", "商品", "商品")).font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(paper, in: RoundedRectangle(cornerRadius: 8)).padding(8)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: offer.title).font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ink).lineLimit(2)
                if !offer.retailer.isEmpty || price != nil {
                    Text(verbatim: [offer.retailer, price ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                        .lineLimit(2)
                }
                if offer.destination == nil {
                    Text(t("Link unavailable", "链接不可用", "連結不可用"))
                } else if price == nil {
                    Text(t("Check price at store", "打开商家查看价格", "開啟商家查看價格"))
                }
                if offer.availability == "in_stock" {
                    Text(t("In stock when checked", "查询时有货", "查詢時有貨"))
                } else if offer.availability == "out_of_stock" {
                    Text(t("Out of stock when checked", "查询时无现货", "查詢時無現貨"))
                }
                if best {
                    Text(t("Lowest verified price for this item", "同款已核实的最低商品价", "同款已核實的最低商品價"))
                        .foregroundStyle(Alpha0Style.plum)
                }
            }
            .foregroundStyle(muted).multilineTextAlignment(.leading)
            .padding(.horizontal, 11).padding(.vertical, 10)
        }
        .frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .background(Color(red: 1, green: 0.973, blue: 0.949).opacity(0.44))
        .clipShape(RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
    }
}

private struct AlphaProductPlaceholder: View {
    var body: some View {
        Image(systemName: "bag").font(.system(size: 30)).foregroundStyle(.secondary).accessibilityHidden(true)
    }
}

private struct AlphaProductThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                AlphaProductPlaceholder()
            }
        }
        .task(id: url) {
            guard image == nil else { return }
            let loaded = try? await Self.fetch(url)
            if !Task.isCancelled { image = loaded }
        }
    }

    // No bearer, cookies, disk cache or redirect to another origin.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration, delegate: AlphaNoRedirects(), delegateQueue: nil)
    }()

    nonisolated private static func fetch(_ url: URL) async throws -> CGImage? {
        let limit = 3 * 1024 * 1024
        var request = URLRequest(url: url)
        request.setValue("image/webp,image/png,image/jpeg,image/*;q=0.8", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= limit,
              ["image/png", "image/jpeg", "image/webp", "image/gif", "image/avif", "image/heic"].contains(response.mimeType ?? "")
        else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { return nil }
            data.append(byte)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 720
        ] as CFDictionary)
    }
}
#endif
