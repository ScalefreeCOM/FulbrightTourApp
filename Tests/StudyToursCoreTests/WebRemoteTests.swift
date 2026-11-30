import XCTest
@testable import StudyToursCore

/// HTTP parsing, sessions and login throttling of the web remote control.
final class WebRemoteTests: XCTestCase {

    func testParsesRequestWithBodyQueryAndCookies() throws {
        let raw = "POST /api/action?x=1&y=a%20b HTTP/1.1\r\nHost: 192.0.2.10:8443\r\nContent-Type: application/json\r\n"
            + "Cookie: other=1; st_session=abc123\r\nContent-Length: 13\r\n\r\n{\"action\":1}\n"
        guard case .complete(let r) = HTTPRequest.parse(Data(raw.utf8)) else { return XCTFail("not parsed") }
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.path, "/api/action")
        XCTAssertEqual(r.query, ["x": "1", "y": "a b"])
        XCTAssertEqual(r.headers["host"], "192.0.2.10:8443")
        XCTAssertEqual(r.cookie("st_session"), "abc123")
        XCTAssertNil(r.cookie("missing"))
        XCTAssertEqual(String(data: r.body, encoding: .utf8), "{\"action\":1}\n")
    }

    func testWaitsForTheWholeRequestAndRejectsGarbage() {
        guard case .incomplete = HTTPRequest.parse(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)) else { return XCTFail() }
        guard case .incomplete = HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc".utf8)) else { return XCTFail() }
        guard case .invalid = HTTPRequest.parse(Data("NONSENSE\r\n\r\n".utf8)) else { return XCTFail() }
        guard case .invalid = HTTPRequest.parse(Data("GET http://evil/ HTTP/1.1\r\n\r\n".utf8)) else { return XCTFail() }
        guard case .invalid = HTTPRequest.parse(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)) else { return XCTFail() }
        guard case .invalid = HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: -5\r\n\r\n".utf8)) else { return XCTFail() }
        guard case .invalid = HTTPRequest.parse(Data(count: HTTPRequest.maxSize + 1)) else { return XCTFail() }
    }

    func testResponseCarriesSecurityHeaders() {
        let s = String(data: HTTPResponse.json(["ok": true]).serialized(), encoding: .utf8) ?? ""
        XCTAssertTrue(s.hasPrefix("HTTP/1.1 200 OK\r\n"))
        for h in ["Content-Security-Policy: default-src 'self'", "X-Frame-Options: DENY", "Cache-Control: no-store",
                  "X-Content-Type-Options: nosniff", "Content-Length: 11", "Connection: close"] {
            XCTAssertTrue(s.contains(h), h)
        }
        XCTAssertTrue(s.hasSuffix("\r\n\r\n{\"ok\":true}"))
    }

    func testSessionsExpire() {
        let s = WebSessions()
        s.idleTimeout = 60; s.maxAge = 300
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let token = s.create(user: "Jane Doe", now: t0)
        XCTAssertEqual(token.count, 64)
        XCTAssertNotEqual(token, s.create(user: "Jane Doe", now: t0))
        XCTAssertEqual(s.validate(token, now: t0.addingTimeInterval(50)), "Jane Doe")
        XCTAssertEqual(s.validate(token, now: t0.addingTimeInterval(100)), "Jane Doe")   // idle timer was extended
        XCTAssertNil(s.validate(token, now: t0.addingTimeInterval(200)))                  // idle too long
        XCTAssertNil(s.validate("guess"))
        XCTAssertNil(s.validate(nil))
        let t2 = s.create(user: "Jane Doe", now: t0)
        for i in 1...5 { XCTAssertNotNil(s.validate(t2, now: t0.addingTimeInterval(Double(i) * 55))) }
        XCTAssertNil(s.validate(t2, now: t0.addingTimeInterval(330)))                     // absolute limit
        let t3 = s.create(user: "Jane Doe")
        s.revoke(t3)
        XCTAssertNil(s.validate(t3))
        XCTAssertTrue(s.cookie("abc").contains("HttpOnly; Secure; SameSite=Strict"))
    }

    func testWrongPasswordsLockOutTheAddressThenEveryone() {
        let s = WebSessions()
        s.maxFailures = 3; s.maxFailuresTotal = 5; s.lockout = 600
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        for _ in 0..<2 { s.recordFailure("192.0.2.1", now: t0) }
        XCTAssertEqual(s.retryAfter("192.0.2.1", now: t0), 0)
        s.recordFailure("192.0.2.1", now: t0)
        XCTAssertEqual(s.retryAfter("192.0.2.1", now: t0.addingTimeInterval(100)), 500)
        XCTAssertEqual(s.retryAfter("192.0.2.2", now: t0), 0)                        // other devices still may
        s.recordFailure("192.0.2.2", now: t0); s.recordFailure("192.0.2.3", now: t0)
        XCTAssertGreaterThan(s.retryAfter("192.0.2.9", now: t0), 0)                  // too many in total
        XCTAssertEqual(s.retryAfter("192.0.2.1", now: t0.addingTimeInterval(601)), 0) // lockout over
        s.recordFailure("192.0.2.4", now: t0)
        s.recordSuccess("192.0.2.4")
    }

    #if os(macOS)
    func testOnlyTheCurrentMacUserMaySignIn() {
        XCTAssertTrue(MacAccount.matchesCurrentUser(MacAccount.shortName))
        XCTAssertTrue(MacAccount.matchesCurrentUser(" \(MacAccount.fullName.uppercased()) "))
        XCTAssertFalse(MacAccount.matchesCurrentUser("root"))
        XCTAssertFalse(MacAccount.matchesCurrentUser(""))
        XCTAssertFalse(MacAccount.verify(user: "root", password: "x"))
        XCTAssertFalse(MacAccount.verify(user: MacAccount.shortName, password: ""))
        XCTAssertFalse(MacAccount.verify(user: MacAccount.shortName, password: "definitely-not-the-password-\(UUID())"))
    }
    #endif

    func testServerAnswersOverTheNetwork() async throws {
        let server = WebServer(identity: nil) { req in
            .json(["path": req.path, "body": String(data: req.body, encoding: .utf8) ?? "", "from": req.remoteAddress])
        }
        let port = try await server.start(port: UInt16.random(in: 40000...50000))
        defer { server.stop() }
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/x")!)
        r.httpMethod = "POST"
        r.httpBody = Data("hello".utf8)
        let (data, resp) = try await URLSession.shared.data(for: r)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: String]
        XCTAssertEqual(json?["path"], "/api/x")
        XCTAssertEqual(json?["body"], "hello")
        XCTAssertEqual(json?["from"], "127.0.0.1")

        // the port is taken now: a second server moves to the next one
        let second = WebServer(identity: nil) { _ in .text("second") }
        let p2 = try await second.start(port: port)
        defer { second.stop() }
        XCTAssertNotEqual(p2, port)
    }
}
