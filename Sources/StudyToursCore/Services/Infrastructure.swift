import Foundation
import Network
import Security
import CryptoKit

// MARK: - Errors

public struct APIError: LocalizedError, Sendable {
    public let service: String
    public let status: Int
    public let body: String
    /// Readable message: Google/Salesforce JSON errors are reduced to their "message" text.
    public var errorDescription: String? { "\(service) error \(status): \(Self.readable(body))" }

    static func readable(_ body: String) -> String {
        if let d = body.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) {
            // {"error": {"message": …, "details": [{"reason": …}]}}  (Google; streaming errors come as a 1-element array)
            let google = (obj as? [String: Any])?["error"] ?? (obj as? [[String: Any]])?.first?["error"]
            if let e = google as? [String: Any], let m = e["message"] as? String {
                guard let reason = googleReason(e) else { return m }
                return "\(m) [\(reason)]" + (googleHint(reason).map { " — \($0)" } ?? "")
            }
            // {"error": "invalid_grant", "error_description": …}  (OAuth)
            if let o = obj as? [String: Any], let m = o["error_description"] as? String { return m }
            // [{"message": …, "errorCode": …}]  (Salesforce)
            if let a = obj as? [[String: Any]], let m = a.first?["message"] as? String { return m }
        }
        return String(body.prefix(400))
    }

    /// Google's machine-readable cause (`ErrorInfo.reason`), e.g. API_KEY_SERVICE_BLOCKED.
    static func googleReason(_ e: [String: Any]) -> String? {
        (e["details"] as? [[String: Any]])?.lazy.compactMap { $0["reason"] as? String }.first
    }

    /// What to do about the common Google API key problems.
    static func googleHint(_ reason: String) -> String? {
        switch reason {
        case "SERVICE_DISABLED":
            return "the Generative Language API is not enabled in the key's Google Cloud project; enable it there or create the key in Google AI Studio"
        case "API_KEY_SERVICE_BLOCKED":
            return "the key's API restrictions do not allow the Generative Language API; allow it in Google Cloud → Credentials or use an unrestricted AI Studio key"
        case "API_KEY_INVALID", "API_KEY_EXPIRED":
            return "the key is invalid or expired; create a new one in Google AI Studio and save it in Settings"
        case "API_KEY_IP_ADDRESS_BLOCKED", "API_KEY_HTTP_REFERRER_BLOCKED", "API_KEY_ANDROID_APP_BLOCKED", "API_KEY_IOS_APP_BLOCKED":
            return "the key's application restrictions block this Mac; remove them in Google Cloud → Credentials"
        case "CONSUMER_SUSPENDED", "BILLING_DISABLED":
            return "the key's Google Cloud project is suspended or has no billing; check the project in Google Cloud"
        case "ACCESS_TOKEN_SCOPE_INSUFFICIENT", "IAM_PERMISSION_DENIED":
            return "the key's project has no access to this model; choose another model in Settings"
        default:
            return nil
        }
    }
}

public struct AppError: LocalizedError, Sendable {
    public let message: String
    public init(_ m: String) { message = m }
    public var errorDescription: String? { message }
}

// MARK: - HTTP

public enum HTTP {
    public static func send(_ req: URLRequest, service: String) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw APIError(service: service, status: code, body: String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    public static func json(_ data: Data) throws -> Any {
        data.isEmpty ? [String: Any]() : try JSONSerialization.jsonObject(with: data)
    }

    public static func formBody(_ params: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&").data(using: .utf8)!
    }
}

// MARK: - Keychain

public enum Keychain {
    static let service = "org.fulbright.studytours"
    /// All secrets live in ONE Keychain item (a JSON dictionary). The app is ad-hoc signed, so after every rebuild
    /// macOS asks once per item — one item means one prompt (none after "Always Allow").
    static let bundleAccount = "secrets"
    /// Items of earlier versions (one per secret); moved into the bundle once, then deleted.
    static let legacyKeys = [Key.sfRefresh, Key.sfInstance, Key.googleSecret, Key.googleRefresh, Key.geminiKey, Key.claudeKey]

    /// In-memory copy: the Keychain is read once per launch.
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: String]?
    }
    private static let store = Store()

    /// Tests point this at a separate service so they never touch the real secrets.
    nonisolated(unsafe) static var serviceOverride: String?
    private static var activeService: String { serviceOverride ?? service }

    /// Uses a separate, normally empty Keychain item (snapshot runs), so the real secrets are never read.
    public static func useSeparateService(_ name: String) {
        serviceOverride = name
        resetCache()
    }

    public static func set(_ value: String?, for key: String) {
        store.lock.lock(); defer { store.lock.unlock() }
        var all = loadLocked()
        if let value, !value.isEmpty { all[key] = value } else { all.removeValue(forKey: key) }
        store.values = all
        write(all)
    }

    public static func get(_ key: String) -> String? {
        store.lock.lock(); defer { store.lock.unlock() }
        return loadLocked()[key]
    }

    /// Forgets the in-memory copy (tests).
    static func resetCache() { store.lock.lock(); store.values = nil; store.lock.unlock() }

    private static func loadLocked() -> [String: String] {
        if let v = store.values { return v }
        var all: [String: String] = [:]
        let items = readBundleItems()
        if !items.isEmpty {
            // Device-local items first, then synced ones on top: a key another device saved wins over an old local copy,
            // and a key only this device has is kept.
            for item in items.sorted(by: { !$0.synced && $1.synced }) { all.merge(item.values) { _, new in new } }
            // Move an item that is still device-local (or a second copy) into the one synced item.
            if syncEnabled, items.contains(where: { !$0.synced }) || items.count > 1 { write(all) }
        } else {
            // first start with this version: collect the old single items, store them as one, delete the old ones
            var found = false
            for k in legacyKeys {
                if let d = readData(k), let v = String(data: d, encoding: .utf8), !v.isEmpty { all[k] = v; found = true }
            }
            if found {
                write(all)
                if !readBundleItems().isEmpty { legacyKeys.forEach(delete) }
            }
        }
        store.values = all
        return all
    }

    /// Whether the secrets sync through iCloud Keychain to the user's other devices (same Apple Account). Off for
    /// tests and snapshot runs, which use a separate service name and must never touch the real Keychain.
    private static var syncEnabled: Bool { serviceOverride == nil }

    /// Matches device-local and synced items alike.
    private static func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: activeService, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
    }

    private static func write(_ all: [String: String]) {
        delete(bundleAccount)
        guard !all.isEmpty, let data = try? JSONEncoder().encode(all) else { return }
        var add = base(bundleAccount)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = "Fulbright Study Tours"
        if syncEnabled {
            add[kSecAttrSynchronizable as String] = true
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return }
            // iCloud Keychain not available to this build (e.g. an ad-hoc signed Mac build): keep the secrets on this device
        }
        add[kSecAttrSynchronizable as String] = false
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }

    private static func readData(_ account: String) -> Data? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Every stored copy of the secrets item: a device-local one and/or one that arrived through iCloud Keychain.
    /// Two queries, because macOS cannot return the data of several items at once.
    private static func readBundleItems() -> [(values: [String: String], synced: Bool)] {
        [false, true].compactMap { synced in
            var q = base(bundleAccount)
            q[kSecAttrSynchronizable as String] = synced
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
                  let dict = try? JSONDecoder().decode([String: String].self, from: d) else { return nil }
            return (dict, synced)
        }
    }

    public enum Key {
        public static let sfRefresh = "salesforce.refreshToken"
        public static let sfInstance = "salesforce.instanceURL"
        public static let googleSecret = "google.clientSecret"
        public static let googleRefresh = "google.refreshToken"
        public static let geminiKey = "gemini.apiKey"
        public static let claudeKey = "claude.apiKey"
        public static let pandaDocKey = "pandadoc.apiKey"
        public static let stripeKey = "stripe.apiKey"
        public static let linkedInSecret = "linkedin.clientSecret"
        /// JSON: access token, expiry and (if LinkedIn issued one) refresh token of the signed-in member.
        public static let linkedInToken = "linkedin.token"
    }
}

// MARK: - PKCE

public struct PKCE: Sendable {
    public let verifier: String
    public let challenge: String

    public init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        verifier = PKCE.b64url(Data(bytes))
        challenge = PKCE.b64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func b64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public static func b64urlDecode(_ s: String) -> Data? {
        var v = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while v.count % 4 != 0 { v += "=" }
        return Data(base64Encoded: v)
    }
}

// MARK: - Loopback OAuth receiver

/// Minimal one-shot HTTP server on 127.0.0.1 that captures the OAuth redirect.
public final class LoopbackReceiver: @unchecked Sendable {
    private let port: UInt16
    private var listener: NWListener?
    private var continuation: CheckedContinuation<[String: String], Error>?
    private let lock = NSLock()

    public init(port: Int) { self.port = UInt16(port) }

    /// The sign-in currently waiting on each port, so a new attempt can replace an old one.
    nonisolated(unsafe) private static var active: [UInt16: LoopbackReceiver] = [:]
    private static let activeLock = NSLock()

    /// Stops a sign-in that is still waiting on this port (e.g. the user pressed Cancel or Connect again).
    public static func cancel(port: Int, reason: String = "Sign-in cancelled.") {
        activeLock.lock(); let r = active[UInt16(port)]; activeLock.unlock()
        r?.finish(.failure(AppError(reason)))
    }

    /// Starts listening, calls `open` (which should launch the browser), and waits for the redirect.
    public func waitForCode(open: @escaping () -> Void) async throws -> [String: String] {
        // A previous attempt may still hold the port: stop it and give the socket a moment to close.
        let previous = Self.activeLock.withLock { () -> LoopbackReceiver? in
            let p = Self.active[port]; Self.active[port] = self; return p
        }
        if let previous {
            previous.finish(.failure(AppError("Sign-in was restarted.")))
            try await Task.sleep(for: .milliseconds(400))
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let l = try NWListener(using: params)
        listener = l
        return try await withCheckedThrowingContinuation { cont in
            lock.lock(); continuation = cont; lock.unlock()
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let e) = state { self?.finish(.failure(e)) }
                if case .ready = state { DispatchQueue.main.async { open() } }
            }
            l.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 300) { [weak self] in
                self?.finish(.failure(AppError("Sign-in timed out")))
            }
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8),
                  let line = req.split(separator: "\r\n").first else { conn.cancel(); return }
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let comps = URLComponents(string: "http://localhost" + parts[1]) else { conn.cancel(); return }
            var q: [String: String] = [:]
            comps.queryItems?.forEach { q[$0.name] = $0.value ?? "" }
            // Ignore favicon and other stray requests.
            guard q["code"] != nil || q["error"] != nil else {
                conn.send(content: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".data(using: .utf8),
                          completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            let html = "<html><body style='font-family:-apple-system;padding:40px'><h2>Signed in.</h2><p>You can close this tab and return to Study Tours.</p></body></html>"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
            if let err = q["error"] {
                self.finish(.failure(AppError("Sign-in failed: \(err) \(q["error_description"] ?? "")")))
            } else {
                self.finish(.success(q))
            }
        }
    }

    private func finish(_ result: Result<[String: String], Error>) {
        lock.lock()
        let c = continuation; continuation = nil
        lock.unlock()
        listener?.cancel()
        Self.activeLock.lock(); if Self.active[port] === self { Self.active[port] = nil }; Self.activeLock.unlock()
        c?.resume(with: result)
    }
}
