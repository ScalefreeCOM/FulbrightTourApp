import Foundation

/// Stripe REST API with a secret or (recommended) restricted key from the Keychain (`stripe.apiKey`).
/// Requests are form-encoded; responses JSON.
public final class StripeClient: @unchecked Sendable {
    public static let base = "https://api.stripe.com"

    public init() {}

    public var isConfigured: Bool { !(Keychain.get(Keychain.Key.stripeKey) ?? "").isEmpty }

    /// Test keys (`sk_test_…`, `rk_test_…`) only touch test data.
    public var isTestMode: Bool { (Keychain.get(Keychain.Key.stripeKey) ?? "").contains("_test_") }

    func request(_ method: String, _ path: String, query: [(String, String)] = [], form: [(String, String)] = [],
                 idempotencyKey: String? = nil) throws -> URLRequest {
        guard let key = Keychain.get(Keychain.Key.stripeKey), !key.isEmpty else {
            throw AppError("No Stripe API key — add it in Settings → Stripe.")
        }
        var c = URLComponents(string: Self.base + path)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var req = URLRequest(url: c.url!)
        req.httpMethod = method
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let idempotencyKey { req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }
        if method == "POST" {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(Self.formEncode(form).utf8)
        }
        return req
    }

    /// `a=1&b%5Bc%5D=2` — keys and values percent-encoded for form bodies.
    static func formEncode(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        return pairs.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
    }

    public func get(_ path: String, query: [(String, String)] = []) async throws -> JSONValue {
        JSONValue(any: try HTTP.json(try await HTTP.send(try request("GET", path, query: query), service: "Stripe")))
    }

    public func post(_ path: String, form: [(String, String)], idempotencyKey: String? = nil) async throws -> JSONValue {
        JSONValue(any: try HTTP.json(try await HTTP.send(try request("POST", path, form: form, idempotencyKey: idempotencyKey),
                                                         service: "Stripe")))
    }
}
