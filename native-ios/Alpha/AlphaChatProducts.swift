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
    let thumbnail: URL?
    let price: String?

    enum Key: String, CodingKey { case title, retailer, url, image_url, price_amount, currency }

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
        let link = AlphaProductURL.listing(string(.url))
        destination = link
        thumbnail = link.flatMap { AlphaProductURL.image(string(.image_url), for: $0) }
        let amount = string(.price_amount) ?? (try? row?.decode(Decimal.self, forKey: .price_amount))
            .map { NSDecimalNumber(decimal: $0).stringValue }
        if let amount, let currency = string(.currency),
           ["AUD","CAD","CHF","CNY","EUR","GBP","HKD","INR","JPY","KRW","MXN","MYR","NZD","SGD","TWD","USD","ZAR"].contains(currency),
           amount.range(of: #"^[0-9]{1,12}(?:\.[0-9]{1,6})?$"#, options: .regularExpression) != nil {
            price = "\(currency) \(amount)"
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

struct AlphaProductComparison {
    let status: String
    let offers: [AlphaProductOffer]

    init?(status: String?, rows: [AlphaProductOffer]?) {
        guard let status, ["ready", "links_only", "no_results", "unavailable"].contains(status) else { return nil }
        self.status = status
        var seen = Set<URL>()
        offers = ["ready", "links_only"].contains(status) ? (rows ?? []).filter { row in
            guard !row.title.isEmpty else { return false }
            return row.destination.map { seen.insert($0).inserted } ?? true
        } : []
    }
}

struct AlphaProductCards: View {
    let comparison: AlphaProductComparison
    let language: String
    let showThumbnails: Bool
    let hasReply: Bool

    var body: some View {
        if !comparison.offers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(comparison.offers.enumerated()), id: \.offset) { _, offer in
                    if let url = offer.destination {
                        Link(destination: url) { row(offer) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("product.link")
                    } else {
                        row(offer).accessibilityIdentifier("product.unlinked")
                    }
                }
            }.padding(.top, 6)
        } else if !hasReply {
            Text(comparison.status == "unavailable"
                 ? localizedChatCopy(language, "Product search is temporarily unavailable.", "商品查询暂时不可用。", "商品查詢暫時不可用。")
                 : localizedChatCopy(language, "No matching products found.", "未找到匹配的商品。", "未找到符合的商品。"))
        }
    }

    private func row(_ offer: AlphaProductOffer) -> some View {
        HStack(spacing: 10) {
            if showThumbnails, let url = offer.thumbnail {
                AlphaProductThumbnail(url: url).id(url)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: offer.title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if !offer.retailer.isEmpty {
                    Text(verbatim: offer.retailer).font(.caption).foregroundStyle(.secondary)
                }
                if comparison.status == "ready", let price = offer.price {
                    Text(verbatim: price).font(.subheadline.weight(.medium)).foregroundColor(Alpha0Style.plum)
                }
            }
            Spacer(minLength: 0)
            if offer.destination != nil {
                Image(systemName: "arrow.up.right").font(.footnote).foregroundColor(Alpha0Style.plum).accessibilityHidden(true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(Color.white.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Alpha0Style.plum.opacity(0.13)))
        .contentShape(Rectangle())
    }
}

private struct AlphaProductThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                Color.clear.frame(width: 0, height: 0)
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
        let (bytes, response) = try await session.bytes(from: url)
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
            kCGImageSourceThumbnailMaxPixelSize: 192
        ] as CFDictionary)
    }
}
#endif
