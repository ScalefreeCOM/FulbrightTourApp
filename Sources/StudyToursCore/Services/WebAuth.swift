import Foundation
import Security
import CryptoKit
#if os(macOS)
import OpenDirectory
import SystemConfiguration
#endif

// MARK: - Sessions and login throttling

/// Browser sessions of the web remote control (memory only: restarting the app signs every browser out).
public final class WebSessions: @unchecked Sendable {
    public static let cookieName = "st_session"
    /// Signed out after this long without a request …
    public var idleTimeout: TimeInterval = 4 * 3600
    /// … and at the latest after this long.
    public var maxAge: TimeInterval = 24 * 3600
    /// Wrong passwords per address (and in total) before logins are refused for `lockout`.
    public var maxFailures = 5
    public var maxFailuresTotal = 20
    public var lockout: TimeInterval = 15 * 60

    private struct Session { let created: Date; var lastSeen: Date; let user: String }
    private var sessions: [String: Session] = [:]
    private var failures: [String: [Date]] = [:]
    private let lock = NSLock()

    public init() {}

    /// Unguessable token (256 bit).
    public static func newToken() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b.map { String(format: "%02x", $0) }.joined()
    }

    public func create(user: String, now: Date = Date()) -> String {
        let t = Self.newToken()
        lock.withLock { sessions[t] = Session(created: now, lastSeen: now, user: user) }
        return t
    }

    /// The signed-in user for this token, or nil (unknown or expired). Extends the idle timeout.
    public func validate(_ token: String?, now: Date = Date()) -> String? {
        guard let token, !token.isEmpty else { return nil }
        return lock.withLock {
            guard var s = sessions[token] else { return nil }
            if now.timeIntervalSince(s.lastSeen) > idleTimeout || now.timeIntervalSince(s.created) > maxAge {
                sessions[token] = nil; return nil
            }
            s.lastSeen = now; sessions[token] = s
            return s.user
        }
    }

    public func revoke(_ token: String?) { if let token { lock.withLock { sessions[token] = nil } } }
    public func revokeAll() { lock.withLock { sessions = [:] } }
    public var activeCount: Int { lock.withLock { sessions.count } }

    /// Seconds until this address may try again (0 = allowed). Counts recent failures per address and in total,
    /// so guessing from many addresses is slowed down too.
    public func retryAfter(_ address: String, now: Date = Date()) -> Int {
        lock.withLock {
            let cutoff = now.addingTimeInterval(-lockout)
            failures = failures.mapValues { $0.filter { $0 > cutoff } }.filter { !$0.value.isEmpty }
            let mine = failures[address] ?? []
            let all = failures.values.flatMap { $0 }
            var blockedUntil: Date?
            if mine.count >= maxFailures, let last = mine.max() { blockedUntil = last.addingTimeInterval(lockout) }
            if all.count >= maxFailuresTotal, let last = all.max() {
                blockedUntil = max(blockedUntil ?? .distantPast, last.addingTimeInterval(lockout))
            }
            return blockedUntil.map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) } ?? 0
        }
    }

    public func recordFailure(_ address: String, now: Date = Date()) {
        lock.withLock { failures[address, default: []].append(now) }
    }

    public func recordSuccess(_ address: String) { lock.withLock { failures[address] = nil } }

    /// Set-Cookie value: not readable by scripts, HTTPS only, never sent along from other sites.
    public func cookie(_ token: String) -> String {
        "\(Self.cookieName)=\(token); Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=\(Int(maxAge))"
    }
    public static let clearCookie = "\(cookieName)=; Path=/; HttpOnly; Secure; SameSite=Strict; Max-Age=0"
}

#if os(macOS)

// MARK: - Mac account

/// Checks a password against the macOS account that runs the app (the same check as unlocking the Mac).
public enum MacAccount {
    /// Short name and full name of the user running the app; either may be typed as user name.
    public static var shortName: String { NSUserName() }
    public static var fullName: String { NSFullUserName() }

    public static func matchesCurrentUser(_ typed: String) -> Bool {
        let t = typed.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && (t == shortName || t.caseInsensitiveCompare(fullName) == .orderedSame)
    }

    /// Blocking (Open Directory) — call off the main thread. Only the current user can sign in.
    public static func verify(user typed: String, password: String) -> Bool {
        guard matchesCurrentUser(typed), !password.isEmpty else { return false }
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: shortName, attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Self-signed TLS certificate

/// Certificate for the web remote control, created once per Mac with the system's `openssl` and kept in the
/// app's data folder. Self-signed: the browser warns once; the fingerprint lets the user check it is this Mac.
public enum WebCertificate {
    public static var directory: URL { Store.directory.appendingPathComponent("WebRemote", isDirectory: true) }
    static var keyFile: URL { directory.appendingPathComponent("key.pem") }
    static var certFile: URL { directory.appendingPathComponent("cert.pem") }

    /// Bonjour name of this Mac without ".local" (System Settings → General → Sharing → Local hostname).
    public static var localHostName: String? { SCDynamicStoreCopyLocalHostName(nil) as String? }

    public struct Loaded { public let identity: SecIdentity; public let fingerprint: String }

    /// Loads the certificate, creating it first if needed (or if `renew`).
    public static func load(renew: Bool = false) throws -> Loaded {
        let fm = FileManager.default
        if renew { try? fm.removeItem(at: keyFile); try? fm.removeItem(at: certFile) }
        if !fm.fileExists(atPath: keyFile.path) || !fm.fileExists(atPath: certFile.path) { try create() }
        // PKCS#12 bundle with a one-time passphrase, imported into memory only
        let pass = WebSessions.newToken()
        let p12 = directory.appendingPathComponent("identity-\(UUID().uuidString).p12")
        defer { try? fm.removeItem(at: p12) }
        try openssl(["pkcs12", "-export", "-inkey", keyFile.path, "-in", certFile.path, "-out", p12.path,
                     "-name", "Fulbright Study Tours", "-passout", "env:ST_P12_PASS"], env: ["ST_P12_PASS": pass])
        let data = try Data(contentsOf: p12)
        var options: [String: Any] = [kSecImportExportPassphrase as String: pass]
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let id = first[kSecImportItemIdentity as String] else {
            throw AppError("Could not load the web certificate (\(status)).")
        }
        let identity = id as! SecIdentity
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        return Loaded(identity: identity, fingerprint: cert.map(fingerprint) ?? "")
    }

    /// SHA-256 fingerprint as browsers show it (AB:CD:…).
    public static func fingerprint(_ cert: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func create() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let local = localHostName ?? ""
        var san = ["DNS:localhost", "IP:127.0.0.1"]
        if !local.isEmpty { san.append("DNS:\(local).local") }
        san += NetworkAddresses.ipv4().map { "IP:\($0)" }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "825",
                     "-keyout", keyFile.path, "-out", certFile.path,
                     "-subj", "/CN=Fulbright Study Tours (\(local.isEmpty ? "Mac" : local))",
                     "-addext", "subjectAltName=\(san.joined(separator: ","))"])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
    }

    private static func openssl(_ args: [String], env: [String: String] = [:]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AppError("openssl failed: \(msg.prefix(300))")
        }
    }
}
#endif
