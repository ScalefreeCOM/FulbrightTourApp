import Foundation
import Network

// MARK: - HTTP messages

/// One HTTP/1.1 request as received by `WebServer` (headers lower-cased; one request per connection).
public struct HTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var headers: [String: String]
    public var body: Data
    /// IP address of the browser (used to slow down password guessing).
    public var remoteAddress: String = ""

    public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:],
                body: Data = Data(), remoteAddress: String = "") {
        self.method = method; self.path = path; self.query = query; self.headers = headers
        self.body = body; self.remoteAddress = remoteAddress
    }

    public static let maxSize = 1 << 20

    public enum Parse { case incomplete, invalid, complete(HTTPRequest) }

    /// Parses what has arrived so far. `incomplete` = wait for more bytes.
    public static func parse(_ data: Data) -> Parse {
        guard data.count <= maxSize else { return .invalid }
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard start.count == 3, start[2].hasPrefix("HTTP/1."), start[1].hasPrefix("/") else { return .invalid }
        var headers: [String: String] = [:]
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { return .invalid }
            headers[l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return .invalid }       // chunked uploads are not needed
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid }
        let bodyStart = end.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return .incomplete }
        let body = Data(data[bodyStart..<(bodyStart + length)])
        let comps = URLComponents(string: "http://h" + start[1])
        var q: [String: String] = [:]
        comps?.queryItems?.forEach { q[$0.name] = $0.value ?? "" }
        return .complete(HTTPRequest(method: String(start[0]), path: comps?.path ?? String(start[1]), query: q,
                                     headers: headers, body: body))
    }

    /// Value of one cookie from the Cookie header.
    public func cookie(_ name: String) -> String? {
        for part in (headers["cookie"] ?? "").split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == name { return kv[1] }
        }
        return nil
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [(String, String)]
    public var body: Data

    public init(status: Int = 200, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }

    public static func text(_ s: String, status: Int = 200, type: String = "text/plain; charset=utf-8") -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", type)], body: Data(s.utf8))
    }

    public static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let body = (try? e.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: [("Content-Type", "application/json; charset=utf-8")], body: body)
    }

    public static func error(_ message: String, status: Int) -> HTTPResponse { .json(["error": message], status: status) }

    static func reason(_ s: Int) -> String {
        switch s {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        default: return s >= 500 ? "Server Error" : "Status"
        }
    }

    /// Wire format; adds length, connection and the security headers every page needs.
    public func serialized() -> Data {
        var h = headers
        let has = { (n: String) in h.contains { $0.0.lowercased() == n.lowercased() } }
        if !has("Cache-Control") { h.append(("Cache-Control", "no-store")) }
        h.append(("X-Content-Type-Options", "nosniff"))
        h.append(("X-Frame-Options", "DENY"))
        h.append(("Referrer-Policy", "no-referrer"))
        h.append(("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"))
        h.append(("Strict-Transport-Security", "max-age=86400"))
        h.append(("Content-Length", "\(body.count)"))
        h.append(("Connection", "close"))
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in h { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8) + body
    }
}

// MARK: - Server

/// Small HTTPS server inside the app (no daemon): one request per connection, runs while the app runs.
public final class WebServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private let queue = DispatchQueue(label: "studytours.webserver")
    private var listener: NWListener?
    private let tls: sec_identity_t?
    private let handler: Handler
    public private(set) var port: UInt16 = 0

    /// `identity` nil = plain HTTP (tests only).
    public init(identity: SecIdentity?, handler: @escaping Handler) {
        tls = identity.flatMap { sec_identity_create($0) }
        self.handler = handler
    }

    /// Listens on all interfaces. Tries `port`, then the next ports if it is taken; returns the port in use.
    public func start(port preferred: UInt16, attempts: Int = 10) async throws -> UInt16 {
        var lastError: Error = AppError("No free port")
        for p in preferred..<(preferred &+ UInt16(max(1, attempts))) {
            do { try await listen(on: p); port = p; return p } catch { lastError = error }
        }
        throw lastError
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        guard let tls else { return NWParameters(tls: nil, tcp: tcp) }
        let t = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(t.securityProtocolOptions, tls)
        sec_protocol_options_set_min_tls_protocol_version(t.securityProtocolOptions, .TLSv12)
        return NWParameters(tls: t, tcp: tcp)
    }

    private func listen(on port: UInt16) async throws {
        let params = parameters()
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = Once()
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { cont.resume() }
                case .failed(let e), .waiting(let e): once.run { l.cancel(); cont.resume(throwing: e) }
                case .cancelled: once.run { cont.resume(throwing: AppError("Cancelled")) }
                default: break
                }
            }
            l.start(queue: queue)
        }
        listener = l
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        // a browser that opens a connection and never sends anything must not hold it forever
        queue.asyncAfter(deadline: .now() + 30) { c.cancel() }
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            switch HTTPRequest.parse(buf) {
            case .incomplete where error == nil && !complete:
                self.receive(c, buffer: buf)
            case .complete(var req):
                if case .hostPort(let host, _) = c.endpoint { req.remoteAddress = "\(host)".components(separatedBy: "%").first ?? "" }
                let handler = self.handler
                Task {
                    let res = await handler(req)
                    c.send(content: res.serialized(), completion: .contentProcessed { _ in c.cancel() })
                }
            default:
                let tooBig = buf.count > HTTPRequest.maxSize
                c.send(content: HTTPResponse.text(tooBig ? "Too large" : "Bad request", status: tooBig ? 413 : 400).serialized(),
                       completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }
}

/// Runs a closure at most once (state handlers can fire repeatedly).
private final class Once: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ f: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true; f()
    }
}

// MARK: - Addresses

public enum NetworkAddresses {
    /// IPv4 addresses of the active network interfaces (Wi-Fi/Ethernet first), without loopback.
    public static func ipv4() -> [String] {
        var out: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  (i.ifa_flags & UInt32(IFF_UP)) != 0, (i.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }     // self-assigned: not reachable from other devices
            out.append((String(cString: i.ifa_name), ip))
        }
        return out.sorted { ($0.0.hasPrefix("en") ? 0 : 1, $0.0) < ($1.0.hasPrefix("en") ? 0 : 1, $1.0) }.map(\.1)
    }
}
