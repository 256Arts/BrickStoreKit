import Foundation

extension BrickLink {
    public enum AccountError: Error, Equatable, LocalizedError {
        /// No access token has been entered.
        case notSignedIn
        /// Not a BrickStore access token (171 base64url characters).
        case malformedAccessToken
        /// BrickLink rejected the access token, or the session it handed out.
        case authenticationFailed(String)
        case http(Int)
        /// BrickLink answered with something we can't parse (often an HTML error page).
        case invalidResponse(String)
        /// The order, cart or wanted list isn't in the account (any more).
        case notFound(String)

        public var errorDescription: String? {
            switch self {
            case .notSignedIn: String(localized: "Not signed in to BrickLink.")
            case .malformedAccessToken: String(localized: "This is not a valid BrickLink access token.")
            case let .authenticationFailed(reason): String(localized: "BrickLink sign-in failed: \(reason)")
            case let .http(code): "HTTP \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))"
            case let .invalidResponse(reason): String(localized: "Unexpected response from BrickLink: \(reason)")
            case let .notFound(name): String(localized: "\(name) is no longer in your BrickLink account.")
            }
        }
    }

    /// Authenticated access to bricklink.com (`Core::retrieveAuthenticated`).
    ///
    /// BrickLink issues BrickStore an *access token* (bricklink.com/v3/brickstore-access-management.page,
    /// "Renew Token"). It is exchanged for a short-lived session token, which every request carries in the
    /// `x-bl-session-token` header next to BrickStore's client id. A request bounced to the sign-in page
    /// (302 to `auth/sign-in?`, or 401) drops the session, signs in again once and is retried.
    public actor AccountClient {
        static let clientID = "ca629c09-4d8c-45dc-8a6f-bfb2b058f720"
        static let sessionURL = URL(string: "https://account.prod.member.bricklink.info/api/v1/actions/verify-and-create-session")!
        public static let defaultUserAgent = "Br1ckstore/2026.9.1 (BrickStoreKit)"

        /// Where a request's response went, for recording fixtures (`(request, response, body)`).
        public typealias Recorder = @Sendable (URLRequest, HTTPURLResponse, Data) -> Void

        public struct Response: Sendable {
            public var status: Int
            public var data: Data
            /// `Location` of an unfollowed redirect.
            public var location: URL?
        }

        private let session: URLSession
        private let userAgent: String
        private let recorder: Recorder?
        private var accessToken: String?
        private var sessionToken: String?
        private var login: Task<String, any Error>?

        public init(session: URLSession = .shared, userAgent: String = AccountClient.defaultUserAgent, recorder: Recorder? = nil) {
            self.session = session
            self.userAgent = userAgent
            self.recorder = recorder
        }

        /// Whether the access token's format is plausible (base64url, 171 characters), like the desktop
        /// settings dialog checks. The demo account's token counts too.
        public nonisolated static func isWellFormed(accessToken: String) -> Bool {
            if accessToken == demoAccessToken { return true }
            return accessToken.utf8.count == 171 && accessToken.utf8.allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5a) || ($0 >= 0x61 && $0 <= 0x7a) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2d || $0 == 0x5f
            }
        }

        /// Replaces the access token; drops the current session (`Core::setAccessToken`).
        public func setAccessToken(_ token: String?) {
            let token = token?.isEmpty == true ? nil : token
            guard token != accessToken else { return }
            accessToken = token
            sessionToken = nil
            login?.cancel()
            login = nil
        }

        public var hasAccessToken: Bool { accessToken != nil }
        public var isAuthenticated: Bool { sessionToken != nil }

        /// Signs in now (requests do it on demand).
        public func authenticate() async throws {
            _ = try await currentSessionToken()
        }

        private func currentSessionToken() async throws -> String {
            if let sessionToken { return sessionToken }
            if let login { return try await login.value }
            guard let accessToken else { throw AccountError.notSignedIn }
            if Self.isDemo(accessToken: accessToken) {
                sessionToken = BrickLink.DemoAccount.sessionToken
                return BrickLink.DemoAccount.sessionToken
            }
            let session = session, userAgent = userAgent, recorder = recorder
            let task = Task { try await Self.createSession(accessToken: accessToken, session: session, userAgent: userAgent, recorder: recorder) }
            login = task
            do {
                let token = try await task.value
                if login == task { login = nil }
                if self.accessToken == accessToken { sessionToken = token }
                return token
            } catch {
                if login == task { login = nil }
                throw error
            }
        }

        private static func createSession(accessToken: String, session: URLSession, userAgent: String,
                                          recorder: Recorder?) async throws -> String {
            var request = URLRequest(url: sessionURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(clientID, forHTTPHeaderField: "x-bl-tpa-client-id")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["clientId": clientID, "clientToken": accessToken], options: .sortedKeys)
            let (data, http) = try await load(request, session: session)
            recorder?(request, http, data)
            guard http.statusCode == 200 else {
                throw AccountError.authenticationFailed(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AccountError.authenticationFailed("<unknown error>")
            }
            guard let token = json["sessionToken"] as? String else { throw AccountError.authenticationFailed("<unknown error>") }
            guard !token.isEmpty else { throw AccountError.authenticationFailed("empty session token") }
            return token
        }

        /// Sends an authenticated request. Redirects are followed unless `followRedirects` is off, in which
        /// case a 3xx comes back with its `location`. Non-2xx/3xx statuses throw.
        public func send(_ method: String = "GET", _ url: URL, form: KeyValuePairs<String, String> = [:],
                         followRedirects: Bool = true) async throws -> Response {
            try await send(method, url, fields: form.map { ($0.key, $0.value) }, followRedirects: followRedirects)
        }

        public func send(_ method: String, _ url: URL, fields form: [(String, String)],
                         followRedirects: Bool = true) async throws -> Response {
            if Self.isDemo(accessToken: accessToken) {
                _ = try await currentSessionToken()
                return try BrickLink.DemoAccount.response(method, url, form: form)
            }
            var method = method, url = url, body: Data?
            let encoded = Self.formEncode(form)
            if method == "GET" {
                if !encoded.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    c.percentEncodedQuery = encoded
                    url = c.url ?? url
                }
            } else {
                body = Data(encoded.utf8)
            }
            var reauthenticated = false
            var redirects = 0
            while true {
                let token = try await currentSessionToken()
                var request = URLRequest(url: url)
                request.httpMethod = method
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue(Self.clientID, forHTTPHeaderField: "x-bl-tpa-client-id")
                request.setValue(token, forHTTPHeaderField: "x-bl-session-token")
                if let body {
                    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                    request.httpBody = body
                }
                let (data, http) = try await Self.load(request, session: session)
                recorder?(request, http, data)
                let location = http.value(forHTTPHeaderField: "Location").flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }

                let isRedirect = (300 ..< 400).contains(http.statusCode) && http.statusCode != 304
                let lostSession = http.statusCode == 401
                    || (isRedirect && location?.absoluteString.contains("auth/sign-in?") == true)
                if lostSession {
                    if sessionToken == token { sessionToken = nil }
                    guard !reauthenticated else { throw AccountError.authenticationFailed("BrickLink rejected the session") }
                    reauthenticated = true
                    continue
                }
                if isRedirect, followRedirects, let location {
                    redirects += 1
                    guard redirects <= 10 else { throw AccountError.invalidResponse("too many redirects") }
                    if http.statusCode != 307, http.statusCode != 308 { method = "GET"; body = nil }
                    url = location
                    continue
                }
                guard (200 ..< 400).contains(http.statusCode) else { throw AccountError.http(http.statusCode) }
                return Response(status: http.statusCode, data: data, location: location)
            }
        }

        private static func load(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
            guard let http = response as? HTTPURLResponse else { throw AccountError.invalidResponse("not HTTP") }
            return (data, http)
        }

        /// `application/x-www-form-urlencoded` like `QUrlQuery::toString(FullyEncoded)`, but strict:
        /// everything except unreserved characters is percent-encoded.
        nonisolated static func formEncode(_ form: [(String, String)]) -> String {
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            func escape(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s }
            return form.map { escape($0.0) + "=" + escape($0.1) }.joined(separator: "&")
        }
    }
}

/// Hands redirects back to `AccountClient`, which needs to see sign-in bounces.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
