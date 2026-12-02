import Foundation

/// LinkedIn Member Data Portability API (3rd party), under the EU Digital Markets Act. Optional: it needs a LinkedIn
/// developer app approved for the "Member Data Portability (3rd Party)" product, and only members in the EEA can
/// consent. A member signs in (OAuth, scope `r_dma_portability_3rd_party`); the app can then read that member's
/// LinkedIn data (snapshot by domain) and their activity of the last 28 days (changelog).
public final class LinkedInClient: @unchecked Sendable {
    public var settings: LinkedInSettings
    public init(settings: LinkedInSettings) { self.settings = settings }

    static let api = "https://api.linkedin.com/rest"
    /// The only version the snapshot endpoint accepts.
    static let version = "202312"
    static let scope = "r_dma_portability_3rd_party"

    struct Token: Codable, Equatable {
        var access: String
        var expires: Date
        var refresh: String?
        var refreshExpires: Date?
    }

    // MARK: State

    /// The LinkedIn app is set up (client ID and secret). Without it the LinkedIn functions don't exist.
    public var isConfigured: Bool { !settings.clientId.isEmpty && !(Keychain.get(Keychain.Key.linkedInSecret) ?? "").isEmpty }

    /// A member has signed in and the sign-in has not expired (or can be renewed).
    public var isConnected: Bool {
        guard let t = Self.storedToken() else { return false }
        return t.expires > Date() || (t.refresh != nil && (t.refreshExpires ?? .distantFuture) > Date())
    }

    /// When the member's sign-in ends (LinkedIn tokens last about 60 days).
    public var connectedUntil: Date? { Self.storedToken().map { $0.refreshExpires ?? $0.expires } }

    static func storedToken() -> Token? {
        guard let s = Keychain.get(Keychain.Key.linkedInToken), let d = s.data(using: .utf8) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(Token.self, from: d)
    }

    static func store(_ t: Token?) {
        guard let t else { Keychain.set(nil, for: Keychain.Key.linkedInToken); return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        Keychain.set(String(data: (try? enc.encode(t)) ?? Data(), encoding: .utf8), for: Keychain.Key.linkedInToken)
    }

    /// Token from LinkedIn's `accessToken` response.
    static func token(from r: [String: Any], now: Date = Date()) throws -> Token {
        guard let access = r["access_token"] as? String, !access.isEmpty else { throw AppError("LinkedIn did not return an access token.") }
        let expiresIn = (r["expires_in"] as? NSNumber)?.doubleValue ?? 0
        let refreshIn = (r["refresh_token_expires_in"] as? NSNumber)?.doubleValue
        return Token(access: access, expires: now.addingTimeInterval(expiresIn - 60), refresh: r["refresh_token"] as? String,
                     refreshExpires: refreshIn.map { now.addingTimeInterval($0) })
    }

    /// LinkedIn's own redirect page (the one registered for the app). LinkedIn sends the browser there with the
    /// authorization code in the address, so the app cannot receive it itself: the user pastes that address.
    public static let redirectURI = "https://www.linkedin.com/developers/tools/oauth/redirect"

    private let stateLock = NSLock()
    private var pendingState: String?

    // MARK: Sign-in

    /// Step 1: the consent page to open in the browser. Remembers the `state` that step 2 checks.
    public func authorizationURL() throws -> URL {
        guard isConfigured else { throw AppError("Enter the LinkedIn client ID and secret in Settings first.") }
        let state = UUID().uuidString
        stateLock.withLock { pendingState = state }
        var c = URLComponents(string: "https://www.linkedin.com/oauth/v2/authorization")!
        c.queryItems = [.init(name: "response_type", value: "code"), .init(name: "client_id", value: settings.clientId),
                        .init(name: "redirect_uri", value: Self.redirectURI), .init(name: "state", value: state),
                        .init(name: "scope", value: Self.scope)]
        return c.url!
    }

    /// Step 2: the address LinkedIn's redirect page shows (or just the code from it). Exchanges the code.
    public func completeSignIn(pasted: String) async throws {
        let expected = stateLock.withLock { pendingState }
        let code = try Self.code(from: pasted, expectedState: expected)
        try await requestToken(["grant_type": "authorization_code", "code": code, "redirect_uri": Self.redirectURI])
        stateLock.withLock { pendingState = nil }
    }

    /// The authorization code in a pasted redirect address. If the address carries a `state`, it must be the one
    /// of the sign-in that was started (protects against pasting someone else's link).
    static func code(from pasted: String, expectedState: String?) throws -> String {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppError("Paste the address of the LinkedIn page you were sent to.") }
        guard text.contains("?") || text.contains("="),
              let items = URLComponents(string: text.contains("?") ? text : "?" + text)?.queryItems else {
            return text   // just the code
        }
        let q = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if let e = q["error"] {
            throw AppError("LinkedIn sign-in was not completed: \(q["error_description"] ?? e)")
        }
        if let s = q["state"], s != expectedState {
            throw AppError("This address belongs to another sign-in. Click Connect again and paste the new address.")
        }
        guard let code = q["code"], !code.isEmpty else { throw AppError("The address contains no authorization code.") }
        return code
    }

    public func disconnect() { Self.store(nil) }

    private func requestToken(_ params: [String: String]) async throws {
        var p = params
        p["client_id"] = settings.clientId
        p["client_secret"] = Keychain.get(Keychain.Key.linkedInSecret) ?? ""
        var req = URLRequest(url: URL(string: "https://www.linkedin.com/oauth/v2/accessToken")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTP.formBody(p)
        let r = try HTTP.json(try await HTTP.send(req, service: "LinkedIn sign-in")) as? [String: Any] ?? [:]
        var t = try Self.token(from: r)
        if t.refresh == nil, let old = Self.storedToken() { t.refresh = old.refresh; t.refreshExpires = old.refreshExpires }
        Self.store(t)
    }

    /// A valid access token, renewed with the refresh token if LinkedIn issued one.
    private func accessToken() async throws -> String {
        guard let t = Self.storedToken() else { throw AppError("No LinkedIn member is signed in. Connect LinkedIn in Settings.") }
        if t.expires > Date() { return t.access }
        guard let r = t.refresh else {
            disconnect()
            throw AppError("The LinkedIn sign-in has expired. Connect LinkedIn again in Settings.")
        }
        try await requestToken(["grant_type": "refresh_token", "refresh_token": r])
        return Self.storedToken()?.access ?? ""
    }

    // MARK: API

    func request(_ method: String, _ path: String, query: [(String, String)] = []) async throws -> URLRequest {
        var c = URLComponents(string: Self.api + path)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var req = URLRequest(url: c.url!)
        req.httpMethod = method
        req.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        req.setValue(Self.version, forHTTPHeaderField: "Linkedin-Version")
        req.setValue("2.0.0", forHTTPHeaderField: "X-Restli-Protocol-Version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if method == "POST" { req.httpBody = Data("{}".utf8) }
        return req
    }

    public func get(_ path: String, query: [(String, String)]) async throws -> JSONValue {
        JSONValue(any: try HTTP.json(try await HTTP.send(try await request("GET", path, query: query), service: "LinkedIn")))
    }

    /// One page of the member's data in a domain (e.g. PROFILE, POSITIONS); nil when there is no (more) data.
    public func snapshot(domain: String, start: Int) async throws -> JSONValue? {
        do {
            return try await get("/memberSnapshotData", query: [("q", "criteria"), ("domain", domain), ("start", String(start))])
        } catch let e as APIError where Self.isNoData(e) {
            return nil
        }
    }

    /// The member's activity on LinkedIn since `startTime` (at most 28 days back), oldest first.
    public func changelog(since startTime: Date, count: Int) async throws -> JSONValue {
        try await get("/memberChangeLogs", query: [("q", "memberAndApplication"),
                                                   ("startTime", String(Int64(startTime.timeIntervalSince1970 * 1000))),
                                                   ("count", String(Swift.min(Swift.max(count, 1), 50)))])
    }

    /// Whether the member has agreed and since when changelog events are recorded.
    public func authorization() async throws -> JSONValue {
        try await get("/memberAuthorizations", query: [("q", "memberAndApplication")])
    }

    /// Starts recording changelog events for the member (needed once after sign-in).
    public func enableChangelog() async throws {
        _ = try await HTTP.send(try await request("POST", "/memberAuthorizations"), service: "LinkedIn")
    }

    static func isNoData(_ e: APIError) -> Bool { e.status == 404 || e.body.localizedCaseInsensitiveContains("No data found") }
}
