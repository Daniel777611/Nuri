import Foundation

struct Alpha0Update: Equatable {
    let version: String
    let build: String

    var displayVersion: String { "\(version) (\(build))" }
}

struct Alpha0UpdatePromptState {
    private(set) var opening = 0
    private var isBackgrounded = false
    private var offeredThisOpening = false
    private var candidate: Alpha0Update?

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

    mutating func didCheck(_ update: Alpha0Update?, opening: Int) {
        guard self.opening == opening, !isBackgrounded else { return }
        candidate = update
    }

    mutating func offerUpdate() -> Alpha0Update? {
        guard !isBackgrounded, !offeredThisOpening, let candidate else { return nil }
        offeredThisOpening = true
        return candidate
    }
}

enum Alpha0UpdateCheck {
    static let appID = "6846124832"
    static let bundleID = "com.ordashtech.nuri.alpha0"
    static let testFlightAppURL = URL(string: "itms-beta://testflight.apple.com/v1/app/\(appID)")!
    static let testFlightPageURL = URL(string: "https://testflight.apple.com/v1/app/\(appID)")!

    private static let feedURL = URL(string: "https://raw.githubusercontent.com/Daniel777611/Nuri/nuri-ios-release-feed/releases/ios.json")!
    private static let releaseFeed = ReleaseFeed()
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

    static func fetch(bundle: Bundle = .main) async -> Alpha0Update? {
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

            let request = Task { await downloadFeed() }
            pendingRequest = request
            let data = await request.value
            cachedData = data
            checkedAt = ProcessInfo.processInfo.systemUptime
            pendingRequest = nil
            return data
        }
    }

    private static func downloadFeed() async -> Data? {
        var request = URLRequest(url: feedURL, timeoutInterval: 5)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == feedURL,
                  data.count <= 64_000 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    static func candidate(from data: Data, installedBundleID: String, version: String, build: String,
                          os: String, now: Date) -> Alpha0Update? {
        guard installedBundleID == bundleID, data.count <= 64_000,
              let installedVersion = Version(version), let installedBuild = Version(build), let installedOS = Version(os),
              let feed = try? JSONDecoder().decode(Feed.self, from: data), feed.schemaVersion == 1,
              let release = feed.channels.alpha0, release.appId == appID, release.bundleId == bundleID, release.installable,
              let releaseVersion = Version(release.version), let releaseBuild = Version(release.build),
              let minimumOS = Version(release.minimumOSVersion), installedOS >= minimumOS,
              let publishedAt = parseDate(release.publishedAt), let expiresAt = parseDate(release.expiresAt),
              publishedAt <= now.addingTimeInterval(5 * 60), expiresAt > max(publishedAt, now) else { return nil }

        let newer = releaseVersion > installedVersion || (releaseVersion == installedVersion && releaseBuild > installedBuild)
        return newer ? Alpha0Update(version: release.version, build: release.build) : nil
    }

    private static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = .withInternetDateTime
        return formatter.date(from: value)
    }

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

    private struct Feed: Decodable {
        struct Channels: Decodable {
            let alpha0: Release?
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
}
