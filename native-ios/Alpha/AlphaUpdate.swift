import Foundation
#if NURI_PRO
import StoreKit
#endif

#if (NURI_PUBLIC && !NURI_PRO && !NURI_BETA) || (!NURI_PUBLIC && (NURI_PRO || NURI_BETA)) || (NURI_PRO && NURI_BETA)
#error("Expected Alpha, or NURI_PUBLIC with exactly one of NURI_BETA or NURI_PRO")
#endif

struct AlphaUpdate: Equatable {
    let version: String
    let build: String

    var displayVersion: String { build.isEmpty ? version : "\(version) (\(build))" }
}

struct AlphaUpdatePromptState {
    private(set) var opening = 0
    private var isBackgrounded = false
    private var offeredThisOpening = false
    private var candidate: AlphaUpdate?

    mutating func becameActive(alertIsVisible: Bool) {
        guard opening == 0 || isBackgrounded else { return }
        opening += 1
        isBackgrounded = false
        offeredThisOpening = alertIsVisible
        candidate = nil
    }

    mutating func enteredBackground() {
        isBackgrounded = true
    }

    mutating func didCheck(_ update: AlphaUpdate?, opening: Int) {
        guard self.opening == opening, !isBackgrounded else { return }
        candidate = update
    }

    mutating func offerUpdate() -> AlphaUpdate? {
        guard !isBackgrounded, !offeredThisOpening, let candidate else { return nil }
        offeredThisOpening = true
        return candidate
    }
}

enum AlphaUpdateCheck {
    #if NURI_PRO
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6818022351")!
    static let appID = String(appStoreURL.lastPathComponent.dropFirst(2))
    static let bundleID = "com.ordashtech.nuri.nativelab"
    static let installationAccount = "native-lab-installation-id"
    #elseif NURI_BETA
    static let testFlightInstalledURL = URL(string: "itms-beta://testflight.apple.com/v1/app/6831131920")!
    static let appID = testFlightInstalledURL.lastPathComponent
    static let bundleID = "com.ordashtech.nuri.earlyaccess"
    static let installationAccount = "nuri-preview-installation-id"
    static let testFlightAppURL = URL(string: "itms-beta://testflight.apple.com/join/HbTR66kY")!
    static let testFlightPageURL = URL(string: "https://testflight.apple.com/join/HbTR66kY")!
    #else
    static let installationAccount = "nuri-beta-installation-id"
    static let appID = "6831012896"
    static let bundleID = "com.ordashtech.nuri.beta"
    static let testFlightAppURL = URL(string: "itms-beta://testflight.apple.com/v1/app/\(appID)")!
    static let testFlightPageURL = URL(string: "https://testflight.apple.com/v1/app/\(appID)")!
    #endif

    #if !NURI_PRO
    private static let feedURL = URL(string: "https://raw.githubusercontent.com/Daniel777611/Nuri/nuri-ios-release-feed/releases/ios.json")!
    private static let releaseFeed = ReleaseFeed()
    #endif
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 6
        return URLSession(configuration: configuration, delegate: AlphaNoRedirects(), delegateQueue: nil)
    }()

    #if NURI_PRO
    // Only offer an update listed in the current user's App Store storefront.
    // StoreKit returns ISO 3166 alpha-3; Apple's lookup endpoint takes alpha-2.
    static func lookupURL(storefront: String) -> URL? {
        let countries = [
            "AUS":"au", "BEL":"be", "CAN":"ca", "DEU":"de", "ESP":"es", "FRA":"fr",
            "GBR":"gb", "HKG":"hk", "ISR":"il", "ITA":"it", "JPN":"jp", "KOR":"kr",
            "MAC":"mo", "MYS":"my", "NLD":"nl", "SGP":"sg", "TWN":"tw", "USA":"us"
        ]
        let code = storefront.lowercased()
        guard let country = countries[storefront.uppercased()] ?? (countries.values.contains(code) ? code : nil) else { return nil }
        return URL(string: "https://itunes.apple.com/lookup?id=\(appID)&country=\(country)")
    }

    static func fetch(bundle: Bundle = .main) async -> AlphaUpdate? {
        guard let installed = bundle.bundleIdentifier, installed == bundleID,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let storefront = await Storefront.current?.countryCode,
              let url = lookupURL(storefront: storefront),
              let data = await downloadFeed(from: url) else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return candidate(from: data, installedBundleID: installed, version: version,
                         os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    }

    static func candidate(from data: Data, installedBundleID: String, version: String, os: String) -> AlphaUpdate? {
        struct StoreListing: Decodable {
            struct App: Decodable {
                let trackId: Int
                let bundleId: String
                let version: String
                let minimumOsVersion: String
            }
            let resultCount: Int
            let results: [App]
        }
        guard installedBundleID == bundleID, data.count <= 512_000,
              let listing = try? JSONDecoder().decode(StoreListing.self, from: data),
              listing.resultCount == 1, listing.results.count == 1, let app = listing.results.first,
              String(app.trackId) == appID, app.bundleId == bundleID,
              let installedOS = Version(os), let minimumOS = Version(app.minimumOsVersion), installedOS >= minimumOS,
              let installed = Version(version), let available = Version(app.version), available > installed else { return nil }
        return AlphaUpdate(version: app.version, build: "")
    }
    #else
    static func fetch(bundle: Bundle = .main) async -> AlphaUpdate? {
        guard let installedBundleID = bundle.bundleIdentifier, installedBundleID == bundleID,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let data = await releaseFeed.data() else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return candidate(from: data, installedBundleID: installedBundleID, version: version, build: build,
                         os: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", now: Date())
    }

    private actor ReleaseFeed {
        private var pendingRequest: Task<Data?, Never>?
        private var cachedData: Data?
        private var checkedAt: TimeInterval?

        func data() async -> Data? {
            if let checkedAt, ProcessInfo.processInfo.systemUptime - checkedAt < 10 { return cachedData }
            if let pendingRequest { return await pendingRequest.value }

            let request = Task { await downloadFeed(from: feedURL) }
            pendingRequest = request
            let data = await request.value
            cachedData = data
            checkedAt = ProcessInfo.processInfo.systemUptime
            pendingRequest = nil
            return data
        }
    }

    #endif

    private static func downloadFeed(from feedURL: URL) async -> Data? {
        var request = URLRequest(url: feedURL, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == feedURL,
                  data.count <= 512_000 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    #if !NURI_PRO
    static func candidate(from data: Data, installedBundleID: String, version: String, build: String,
                          os: String, now: Date) -> AlphaUpdate? {
        guard installedBundleID == bundleID, data.count <= 64_000,
              let installedVersion = Version(version), let installedBuild = Version(build), let installedOS = Version(os),
              let feed = try? JSONDecoder().decode(Feed.self, from: data), feed.schemaVersion == 1 else { return nil }
        #if NURI_BETA
        guard let release = feed.channels.beta, release.appId == appID else { return nil }
        #else
        guard let release = feed.channels.alpha, release.appId == appID else { return nil }
        #endif
        guard release.bundleId == bundleID, release.installable,
              let releaseVersion = Version(release.version), let releaseBuild = Version(release.build),
              let minimumOS = Version(release.minimumOSVersion), installedOS >= minimumOS,
              let publishedAt = parseDate(release.publishedAt), let expiresAt = parseDate(release.expiresAt),
              publishedAt <= now.addingTimeInterval(5 * 60), expiresAt > max(publishedAt, now) else { return nil }

        let newer = releaseVersion > installedVersion || (releaseVersion == installedVersion && releaseBuild > installedBuild)
        return newer ? AlphaUpdate(version: release.version, build: release.build) : nil
    }

    private static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = .withInternetDateTime
        return formatter.date(from: value)
    }

    #endif

    private struct Version: Comparable {
        let components: [Int]

        init?(_ value: String) {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard value.count <= 64, (1...4).contains(parts.count),
                  parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
            let numbers = parts.compactMap { Int($0) }
            guard numbers.count == parts.count else { return nil }
            components = numbers + Array(repeating: 0, count: 4 - numbers.count)
        }

        static func < (lhs: Version, rhs: Version) -> Bool {
            lhs.components.lexicographicallyPrecedes(rhs.components)
        }
    }

    #if !NURI_PRO
    private struct Feed: Decodable {
        struct Channels: Decodable {
            #if NURI_BETA
            let beta: Release?
            #else
            let alpha: Release?
            #endif
        }

        struct Release: Decodable {
            let appId: String
            let bundleId: String
            let version: String
            let build: String
            let minimumOSVersion: String
            let publishedAt: String
            let expiresAt: String
            let installable: Bool
        }

        let schemaVersion: Int
        let channels: Channels
    }
    #endif
}
