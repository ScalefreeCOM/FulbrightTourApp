import Foundation

/// PandaDoc API (e-signatures for the invitation letters). The API key lives in the Keychain (`pandadoc.apiKey`),
/// created in PandaDoc under Settings → API and Integrations. A sandbox key works the same way (test documents only).
public final class PandaDocClient: @unchecked Sendable {
    public static let base = "https://api.pandadoc.com/public/v1"

    public init() {}

    public var isConfigured: Bool { !(Keychain.get(Keychain.Key.pandaDocKey) ?? "").isEmpty }

    private func request(_ method: String, _ path: String) throws -> URLRequest {
        guard let key = Keychain.get(Keychain.Key.pandaDocKey), !key.isEmpty else {
            throw AppError("No PandaDoc API key — add it in Settings → Connections → PandaDoc.")
        }
        var req = URLRequest(url: URL(string: Self.base + path)!)
        req.httpMethod = method
        req.setValue("API-Key \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    private func json(_ method: String, _ path: String, body: Any? = nil) async throws -> [String: Any] {
        var req = try request(method, path)
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try HTTP.json(try await HTTP.send(req, service: "PandaDoc")) as? [String: Any] ?? [:]
    }

    /// Creates a document from a PDF (multipart: `file` + `data` JSON). Returns the PandaDoc document id.
    /// The document is processed asynchronously (status `document.uploaded` → `document.draft`).
    public func createDocument(pdf: Data, fileName: String, data: [String: Any]) async throws -> String {
        var req = try request("POST", "/documents?upload=")
        let boundary = "studytours-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func add(_ s: String) { body.append(Data(s.utf8)) }
        let safeName = fileName.replacingOccurrences(of: "\"", with: "'")
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: application/pdf\r\n\r\n")
        body.append(pdf)
        add("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"data\"\r\nContent-Type: application/json\r\n\r\n")
        body.append(try JSONSerialization.data(withJSONObject: data))
        add("\r\n--\(boundary)--\r\n")
        req.httpBody = body
        let r = try HTTP.json(try await HTTP.send(req, service: "PandaDoc")) as? [String: Any] ?? [:]
        guard let id = r["id"] as? String else { throw AppError("PandaDoc did not return a document id") }
        return id
    }

    /// Status of a document ("document.draft", "document.sent", "document.completed" …).
    public func status(_ id: String) async throws -> String {
        try await json("GET", "/documents/\(id)")["status"] as? String ?? ""
    }

    /// Waits until an uploaded document is ready to send (`document.draft`).
    public func waitUntilDraft(_ id: String, timeout: TimeInterval = 90) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let s = try await status(id)
            if s == "document.draft" { return }
            if s == "document.error" { throw AppError("PandaDoc could not process the PDF (document.error).") }
            try await Task.sleep(for: .seconds(2))
        }
        throw AppError("PandaDoc is still processing the letter — try “Send for signature” again in a minute.")
    }

    /// Sends the document to its recipients for signature (PandaDoc emails them).
    public func send(_ id: String, subject: String, message: String) async throws {
        _ = try await json("POST", "/documents/\(id)/send", body: ["subject": subject, "message": message, "silent": false])
    }

    /// The (signed) PDF.
    public func download(_ id: String) async throws -> Data {
        try await HTTP.send(try request("GET", "/documents/\(id)/download"), service: "PandaDoc")
    }

    /// Documents, newest first. `query` searches names; `metadata` filters on document metadata.
    public func listDocuments(query: String?, metadata: [String: String] = [:], count: Int = 50) async throws -> [String: Any] {
        var c = URLComponents()
        var items: [URLQueryItem] = [.init(name: "count", value: "\(count)"), .init(name: "order_by", value: "-date_modified")]
        if let query, !query.isEmpty { items.append(.init(name: "q", value: query)) }
        for (k, v) in metadata.sorted(by: { $0.key < $1.key }) { items.append(.init(name: "metadata_\(k)", value: v)) }
        c.queryItems = items
        return try await json("GET", "/documents?" + (c.percentEncodedQuery ?? ""))
    }

    /// Name, status, recipients, metadata and tags of a document.
    public func details(_ id: String) async throws -> [String: Any] {
        try await json("GET", "/documents/\(id)/details")
    }

    /// Link to the document in the PandaDoc app.
    public static func appURL(_ id: String) -> URL? { URL(string: "https://app.pandadoc.com/a/#/documents/\(id)") }
}
