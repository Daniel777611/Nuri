import Foundation

enum AlphaAPIError: LocalizedError {
    case unauthorized
    case emailVerificationRequired
    case invalidRequest
    case invalidResponse
    case unexpectedContentType
    case connection
    case timeout
    case http(status: Int, code: String?)

    var isTransient: Bool {
        switch self {
        case .connection, .timeout, .http(408, _): return true
        case .http(let status, _): return (500...599).contains(status)
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return AlphaLanguage.text("登录已过期，请重新登录。", "Your session expired. Please sign in again.")
        case .invalidRequest:
            return AlphaLanguage.text("这项请求无法发送。", "This request could not be sent.")
        case .invalidResponse, .unexpectedContentType:
            return AlphaLanguage.text("Nuri 返回了无法读取的结果，请重试。", "Nuri returned an unreadable response. Please try again.")
        case .connection:
            return AlphaLanguage.text("暂时无法连接 Nuri，请检查网络后重试。", "Could not connect to Nuri. Check your connection and try again.")
        case .timeout:
            return AlphaLanguage.text("连接超时，请再试一次。", "The request timed out. Please try again.")
        case .emailVerificationRequired:
            return AlphaLanguage.text("请先完成邮箱验证。", "Verify your email address before signing in.")
        case .http(400, "CODE_EXPIRED"):
            return AlphaLanguage.text("验证码已过期，请重新获取。", "This code expired. Request a new code.")
        case .http(400, "CODE_WRONG"):
            return AlphaLanguage.text("验证码不正确，请检查后重试。", "This code is incorrect. Check it and try again.")
        case .http(400, "EMAIL_ALREADY_VERIFIED"):
            return AlphaLanguage.text("邮箱已验证，请直接登录。", "Your email address is already verified. Please sign in.")
        case .http(403, _):
            return AlphaLanguage.text("当前账号无法访问这项功能。", "This account cannot access this feature.")
        case .http(404, _):
            return AlphaLanguage.text("找不到这项内容。", "This content could not be found.")
        case .http(429, _):
            return AlphaLanguage.text("请求太频繁，请稍后重试。", "Too many requests. Please wait and try again.")
        case .http(let status, _) where status >= 500:
            return AlphaLanguage.text("Nuri 服务暂时不可用，请稍后重试。", "Nuri is temporarily unavailable. Please try again later.")
        case .http:
            return AlphaLanguage.text("Nuri 暂时无法处理这项请求，请重试。", "Nuri could not process this request. Please try again.")
        }
    }
}

enum AlphaLanguage {
    static var serverCode: String {
        guard let preferred = Locale.preferredLanguages.first?.lowercased(), preferred.hasPrefix("zh") else { return "en" }
        return preferred.hasPrefix("zh-hant") || preferred.hasPrefix("zh-tw") || preferred.hasPrefix("zh-hk") || preferred.hasPrefix("zh-mo") ? "zh-TW" : "zh-CN"
    }

    static func text(_ chinese: String, _ english: String) -> String {
        serverCode == "en" ? english : chinese
    }
}

struct AlphaAPI {
    // Compile exactly one approved origin into each signed app.
    #if NURI_PRO
    static let baseURL = URL(string: "https://nurifam.app/api")!
    #elseif NURI_BETA
    static let baseURL = URL(string: "https://nuri-git-testing-backend-beta-ordashtech.vercel.app/api")!
    #else
    static let baseURL = URL(string: "https://nuri-git-testing-backend-alpha-ordashtech.vercel.app/api")!
    #endif
    static let aiConsentVersion = "2026-10-01.1"

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: AlphaNoRedirects(), delegateQueue: nil)
    }()

    // A card cannot nominate a host or a generic API resource for a credential.
    // Only the owner-scoped route below may receive the current session token.
    static func readerAssetURL(row: String, asset: String, supplied: String?) -> URL? {
        guard row.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil,
              asset.range(of: #"\Aill_[a-f0-9]{32}\z"#, options: .regularExpression) != nil else { return nil }
        let path = "/feed/daily-post/\(row)/assets/\(asset)"
        let expected = baseURL.absoluteString + path
        guard supplied == expected || supplied == baseURL.path + path else { return nil }
        return URL(string: expected)
    }

    func readerAsset(row: String, asset: String, url: URL, token: String) async throws -> Data {
        guard Self.readerAssetURL(row: row, asset: asset, supplied: url.absoluteString) == url,
              !token.isEmpty else { throw AlphaAPIError.invalidRequest }
        let request = try makeRequest("/feed/daily-post/\(row)/assets/\(asset)", method: "GET",
                                      token: token, accept: "image/jpeg")
        let (data, response) = try await Self.session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == url else { throw AlphaAPIError.invalidResponse }
        if http.statusCode == 401 { throw AlphaAPIError.unauthorized }
        guard http.statusCode == 200, http.mimeType == "image/jpeg",
              (4...160_000).contains(data.count), data.starts(with: [0xff, 0xd8]),
              data.suffix(2).elementsEqual([0xff, 0xd9]) else { throw AlphaAPIError.invalidResponse }
        return data
    }

    func get<T: Decodable>(_ path: String, token: String? = nil) async throws -> T {
        try await decode(makeRequest(path, method: "GET", token: token))
    }

#if !NURI_PUBLIC
    @MainActor
    static func retryCommunityTranslation<T>(while allowed: () -> Bool, operation: () async throws -> T) async throws -> T {
        guard allowed() else { throw CancellationError() }
        do {
            return try await operation()
        } catch let failure as AlphaAPIError where failure.isTransient {
            try await Task.sleep(nanoseconds: 750_000_000)
            guard allowed() else { throw CancellationError() }
            return try await operation()
        }
    }

#endif
    func send<T: Decodable>(
        _ path: String,
        method: String = "POST",
        token: String? = nil,
        timeout: TimeInterval = 30,
        body: some Encodable
    ) async throws -> T {
        var request = try makeRequest(path, method: method, token: token)
        request.timeoutInterval = timeout
        try encode(body, in: &request)
        return try await decode(request)
    }

    func delete(_ path: String, token: String, timeout: TimeInterval, body: some Encodable) async throws {
        var request = try makeRequest(path, method: "DELETE", token: token)
        request.timeoutInterval = timeout
        try encode(body, in: &request)
        try await performDelete(request)
    }

    func delete(_ path: String, token: String, timeout: TimeInterval = 30) async throws {
        var request = try makeRequest(path, method: "DELETE", token: token)
        request.timeoutInterval = timeout
        try await performDelete(request)
    }

    private func performDelete(_ request: URLRequest) async throws {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            throw transportError(error)
        }
        _ = try checkedResponse(response, body: data)
    }

    #if !NURI_PUBLIC
    func productPrivacy(token: String) async throws -> AlphaProductPrivacy {
        var request = try makeRequest("/privacy", method: "GET", token: token)
        request.timeoutInterval = 2
        return try await decode(request)
    }
    #endif

    func stream(
        _ path: String,
        token: String,
        body: some Encodable,
        accepting: String,
        allowJSON: Bool = false
    ) async throws -> (bytes: URLSession.AsyncBytes, isJSON: Bool) {
        var request = try makeRequest(path, method: "POST", token: token, accept: accepting)
        request.timeoutInterval = 120
        try encode(body, in: &request)
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await Self.session.bytes(for: request)
        } catch {
            throw transportError(error)
        }
        let http = try checkedResponse(response)
        if allowJSON && http.mimeType?.lowercased() == "application/json" { return (bytes, true) }
        guard http.mimeType?.caseInsensitiveCompare(accepting) == .orderedSame else {
            throw AlphaAPIError.unexpectedContentType
        }
        return (bytes, false)
    }

    #if !NURI_PUBLIC
    static func isVoiceWAV(_ data: Data) -> Bool {
        // Both Alpha providers return a canonical PCM WAV. Do not report
        // playback for a truncated response or an all-zero audio track.
        guard (46...2_640_044).contains(data.count), data.count.isMultiple(of: 2),
              data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVEfmt ".utf8),
              data.dropFirst(36).starts(with: "data".utf8) else { return false }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func field(_ offset: Int) -> Int {
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            return field(4) == raw.count - 8 && field(16) == 16 && field(20) == 0x0001_0001
                && field(24) == 24_000 && field(28) == 48_000 && field(32) == 0x0010_0002
                && field(40) == raw.count - 44 && raw.dropFirst(44).contains { $0 != 0 }
        }
    }

    private func voiceData(_ request: URLRequest, token: String, grant: AlphaVoiceGrant,
                           verifyHeader: Bool = true) async throws -> Data {
        var authorized = request
        grant.apply(to: &authorized)
        let outbound = authorized
        return try await AlphaVoiceAccess.shared.perform(token: token, grant: grant) {
            let result: (Data, URLResponse)
            do { result = try await Self.session.data(for: outbound) }
            catch { throw transportError(error) }
            let (bytes, response) = result
            let http = try checkedResponse(response, body: bytes)
            guard http.url == outbound.url, http.statusCode == 200 else { throw AlphaAPIError.invalidResponse }
            if verifyHeader { try grant.check(http) }
            if outbound.value(forHTTPHeaderField: "Accept") == "audio/wav" {
                guard http.mimeType == "audio/wav", Self.isVoiceWAV(bytes) else { throw AlphaAPIError.invalidResponse }
            } else if http.mimeType != "application/json" { throw AlphaAPIError.unexpectedContentType }
            return bytes
        }
    }

    func voiceReply<T: Decodable>(path: String, token: String, grant: AlphaVoiceGrant) async throws -> T {
        guard path.hasPrefix("/chat/"), path.hasSuffix("&voice=" + grant.voice.rawValue) else {
            throw AlphaAPIError.invalidRequest
        }
        var request = try makeRequest(path, method: "POST", token: token)
        try encode([String:String](), in: &request)
        let data = try await voiceData(request, token: token, grant: grant)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func voiceCall<T: Decodable>(path: String, token: String, grant: AlphaVoiceGrant,
                                 body: some Encodable) async throws -> T {
        guard path == "/chat/realtime/call" else { throw AlphaAPIError.invalidRequest }
        var request = try makeRequest(path, method: "POST", token: token)
        request.timeoutInterval = 19
        try encode(body, in: &request)
        // Signalling has no audio header. The caller verifies the answer voice and manual_turns.
        let data = try await voiceData(request, token: token, grant: grant, verifyHeader: false)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func voicePreview(grant: AlphaVoiceGrant, locale: String, token: String) async throws -> Data {
        struct Payload: Encodable {
            let voice: AlphaVoice
            let locale: String
            let ai_consent_version = AlphaAPI.aiConsentVersion
        }
        var request = try makeRequest("/voice/preview", method: "POST", token: token, accept: "audio/wav")
        request.timeoutInterval = 32
        try encode(Payload(voice: grant.voice, locale: locale), in: &request)
        return try await voiceData(request, token: token, grant: grant)
    }
    #endif

    enum NarrationMode: String, Sendable { case article, podcast }

    struct NarrationEdition: Sendable {
        let postID: String
        let version: String
        let mode: NarrationMode
    }

    #if !NURI_PUBLIC
    func narrationRequest(text: String, locale: String, voice: AlphaVoice, part: Int,
                          token: String, edition: NarrationEdition?) throws -> URLRequest {
        struct Payload: Encodable {
            let text: String
            let locale: String
            let voice: AlphaVoice
            let part: Int
            let daily_post_id: String?
            let content_version: String?
            let narration_mode: String?
            let ai_consent_version = AlphaAPI.aiConsentVersion
        }
        // The server splits the original script. Each nonempty part consumes
        // at least one scalar. Do not impose the former server's 121-part cap.
        let length = text.unicodeScalars.count
        guard (0..<length).contains(part), length <= 24_000,
              ["en", "zh-CN", "zh-TW"].contains(locale) else { throw AlphaAPIError.invalidRequest }
        if let edition {
            guard (1...96).contains(edition.postID.utf8.count),
                  (1...96).contains(edition.version.utf8.count) else { throw AlphaAPIError.invalidRequest }
        }
        var request = try makeRequest("/push/narration", method: "POST", token: token, accept: "audio/wav")
        request.timeoutInterval = 32
        try encode(Payload(text: text, locale: locale, voice: voice, part: part,
                           daily_post_id: edition?.postID, content_version: edition?.version,
                           narration_mode: edition?.mode.rawValue), in: &request)
        return request
    }
    #endif

    func downloadNarrationPart(text: String, locale: String, voice: AlphaVoice, part: Int,
                               token: String, edition: NarrationEdition? = nil,
                               grant: AlphaVoiceGrant, waitForCapacity: Bool = false) async throws -> AlphaNarrationPart {
        #if NURI_PUBLIC
        // These backends do not provide Alpha narration. Never send article
        // text to a different backend. Callers use on-device speech instead.
        throw AlphaAPIError.invalidRequest
        #else
        guard grant.voice == voice else { throw AlphaVoiceError.mismatch }
        var draft = try narrationRequest(text: text, locale: locale, voice: voice, part: part, token: token, edition: edition)
        grant.apply(to: &draft)
        let request = draft
        return try await AlphaVoiceAccess.shared.perform(token: token, grant: grant) {
            let (temporary, response): (URL, URLResponse)
            var wait = 1, remaining = 65
            while true {
                try grant.validate(token: token)
                let file: URL, reply: URLResponse
                do { (file, reply) = try await Self.session.download(for: request) }
                catch { throw transportError(error) }
                // Only a rejected continuation with an explicit Retry-After is
                // safe to retry. Never replay a timed-out or ambiguous render.
                if waitForCapacity, part > 0, let busy = reply as? HTTPURLResponse,
                   busy.url == request.url, busy.statusCode == 429,
                   let header = busy.value(forHTTPHeaderField: "Retry-After"),
                   let seconds = Int(header), seconds > 0, max(wait, seconds) <= remaining {
                    try? FileManager.default.removeItem(at: file)
                    let delay = max(wait, seconds)
                    remaining -= delay
                    wait = min(30, delay * 2)
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                    continue
                }
                (temporary, response) = (file, reply)
                break
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            let http = try checkedResponse(response)
            try grant.check(http)
            guard http.statusCode == 200, http.url == request.url, http.mimeType == "audio/wav" else {
                throw AlphaAPIError.unexpectedContentType
            }
            let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard let countHeader = http.value(forHTTPHeaderField: "X-Nuri-Narration-Part-Count"),
                  let partCount = Int(countHeader), partCount > 0, partCount <= text.unicodeScalars.count, (0..<partCount).contains(part),
                  http.value(forHTTPHeaderField: "X-Nuri-Narration-Has-More") == (part + 1 < partCount ? "true" : "false"),
                  (46...2_640_044).contains(size),
                  Self.isVoiceWAV(try Data(contentsOf: temporary, options: .mappedIfSafe)) else { throw AlphaAPIError.invalidResponse }
            let owned = FileManager.default.temporaryDirectory.appendingPathComponent("alpha0-narration-part-\(UUID().uuidString).wav")
            try FileManager.default.moveItem(at: temporary, to: owned)
            return AlphaNarrationPart(file: owned, count: partCount)
        }
        #endif
    }

    private func makeRequest(
        _ path: String,
        method: String,
        token: String?,
        accept: String = "application/json"
    ) throws -> URLRequest {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"),
              let url = URL(string: Self.baseURL.absoluteString + path),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == Self.baseURL.host,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.path.hasPrefix("/api/"), !parts.path.contains("\\"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw AlphaAPIError.invalidRequest
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.httpMethod = method
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let token {
            guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw AlphaAPIError.unauthorized
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func encode(_ body: some Encodable, in request: inout URLRequest) throws {
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw AlphaAPIError.invalidRequest
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }

    private func decode<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            throw transportError(error)
        }
        _ = try checkedResponse(response, body: data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw AlphaAPIError.invalidResponse
        }
    }

    private func checkedResponse(_ response: URLResponse, body: Data? = nil) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw AlphaAPIError.invalidResponse }
        if http.statusCode == 401 { throw AlphaAPIError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            // Return only stable service codes, never diagnostics or user content.
            var code: String?
            if let body, body.count <= 4096,
               let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
               let detail = object["detail"] as? String
                    ?? (object["detail"] as? [String: Any])?["code"] as? String
                    ?? (object["error"] as? [String: Any])?["code"] as? String {
                if http.statusCode == 400, detail == "该邮箱已注册" {
                    code = "EMAIL_ALREADY_REGISTERED"
                } else if detail.range(of: "^[A-Z][A-Z0-9_]{0,63}$", options: .regularExpression) != nil {
                    code = detail
                }
            }
            if http.statusCode == 403 && code == "EMAIL_NOT_VERIFIED" { throw AlphaAPIError.emailVerificationRequired }
            throw AlphaAPIError.http(status: http.statusCode, code: code)
        }
        return http
    }

    private func transportError(_ error: Error) -> Error {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            return CancellationError()
        }
        return (error as? URLError)?.code == .timedOut ? AlphaAPIError.timeout : AlphaAPIError.connection
    }
}

final class AlphaNarrationPart: Sendable {
    let file: URL
    let count: Int

    init(file: URL, count: Int) {
        self.file = file
        self.count = count
    }

    deinit { try? FileManager.default.removeItem(at: file) }
}

final class AlphaNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
