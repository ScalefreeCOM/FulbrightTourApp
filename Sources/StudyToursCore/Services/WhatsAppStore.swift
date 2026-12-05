#if os(macOS)
import Foundation
import SQLite3

/// Reads WhatsApp for Mac's local database — read-only, in place (never copied), and only ever one group's
/// messages: every message query is bound to the group JID and restricted to group chats, so direct messages and
/// other groups are never read. Undocumented format: checked against WhatsApp for Mac 2026 (Core Data,
/// `ChatStorage.sqlite`); if WhatsApp changes it the app reports that instead of guessing.
public final class WhatsAppStore: WhatsAppSource, @unchecked Sendable {
    public static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared", isDirectory: true)
    }

    public let folder: URL
    private let lock = NSLock()

    public init(folder: URL = WhatsAppStore.defaultFolder) { self.folder = folder }

    var databaseURL: URL { folder.appendingPathComponent("ChatStorage.sqlite") }
    var messageFolder: URL { folder.appendingPathComponent("Message", isDirectory: true) }

    /// WhatsApp for Mac is installed and has chats.
    /// WhatsApp for Mac is installed (the app, or its data folder — without access, the folder may look empty).
    public var isInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "/Applications/WhatsApp.app") || fm.fileExists(atPath: folder.path)
            || fm.fileExists(atPath: databaseURL.path)
    }

    // MARK: Access

    public enum Access: Equatable, Sendable { case granted, denied, notInstalled }

    /// Whether the app may read WhatsApp's data. Reads no chats: it only opens the database and prepares an empty
    /// query. The first attempt makes macOS ask the user ("… would like to access data from other apps").
    public func checkAccess() -> Access {
        guard isInstalled else { return .notInstalled }
        do {
            _ = try withDatabase { db in try rows(db, "SELECT Z_PK FROM ZWACHATSESSION LIMIT 0", bind: []) { _ in 0 } }
            return .granted
        } catch {
            return .denied
        }
    }

    /// System Settings → Privacy & Security → Full Disk Access (apps can't grant it themselves; macOS has no prompt
    /// for it, only this pane).
    public static let fullDiskAccessSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    // MARK: Queries

    /// Group chats on this Mac (names only — for choosing the program's group), most recent first. Never direct chats.
    public func groups() throws -> [WhatsAppGroup] {
        try withDatabase { db in
            try rows(db, """
                SELECT ZCONTACTJID, ZPARTNERNAME, ZLASTMESSAGEDATE FROM ZWACHATSESSION
                WHERE ZSESSIONTYPE = 1 AND ZCONTACTJID LIKE '%@g.us' AND IFNULL(ZREMOVED, 0) = 0
                ORDER BY ZLASTMESSAGEDATE DESC
                """, bind: []) { s in
                guard let jid = text(s, 0), WhatsAppGroup.isGroupJid(jid) else { return nil }
                return WhatsAppGroup(jid: jid, name: text(s, 1) ?? "", lastMessage: date(s, 2))
            }
        }
    }

    /// The group, if this Mac's WhatsApp is in it.
    public func group(_ jid: String) throws -> WhatsAppGroup? {
        guard WhatsAppGroup.isGroupJid(jid) else { return nil }
        return try withDatabase { db in
            try rows(db, "SELECT ZCONTACTJID, ZPARTNERNAME, ZLASTMESSAGEDATE FROM ZWACHATSESSION WHERE ZSESSIONTYPE = 1 AND ZCONTACTJID = ?1 LIMIT 1",
                     bind: [jid]) { s in WhatsAppGroup(jid: jid, name: text(s, 1) ?? "", lastMessage: date(s, 2)) }.first
        }
    }

    public func messages(group jid: String, from: Date? = nil, to: Date? = nil) throws -> [WhatsAppMessage] {
        guard WhatsAppGroup.isGroupJid(jid) else { throw AppError("Not a WhatsApp group.") }
        return try withDatabase { db in
            try rows(db, """
                SELECT m.ZSTANZAID, m.ZMESSAGEDATE, m.ZISFROMME, m.ZMESSAGETYPE, m.ZTEXT,
                       COALESCE(NULLIF(gm.ZCONTACTNAME, ''), NULLIF(gm.ZFIRSTNAME, ''), NULLIF(m.ZPUSHNAME, '')),
                       i.ZMEDIALOCALPATH, i.ZTITLE
                FROM ZWAMESSAGE m
                JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
                LEFT JOIN ZWAGROUPMEMBER gm ON gm.Z_PK = m.ZGROUPMEMBER
                LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
                WHERE s.ZCONTACTJID = ?1 AND s.ZSESSIONTYPE = 1
                  AND m.ZMESSAGEDATE >= ?2 AND m.ZMESSAGEDATE < ?3
                ORDER BY m.ZMESSAGEDATE, m.Z_PK
                """, bind: [jid, (from ?? .distantPast).timeIntervalSinceReferenceDate, (to ?? .distantFuture).timeIntervalSinceReferenceDate]) { s in
                let body = text(s, 4) ?? "", caption = text(s, 7) ?? ""
                let type = Int(sqlite3_column_int(s, 3))
                guard let id = text(s, 0), let when = date(s, 1),
                      let kind = WhatsAppMessage.kind(type: type, hasText: !body.isEmpty) else { return nil }
                let shown = body.isEmpty ? caption : body
                if kind == .text && shown.isEmpty { return nil }
                // vCard/location payloads stay out (phone numbers, addresses)
                let t = (kind == .contact || kind == .location) ? "" : shown
                return WhatsAppMessage(id: id, date: when, sender: sanitizedName(text(s, 5)), fromMe: sqlite3_column_int(s, 2) != 0,
                                       kind: kind, text: t, mediaPath: text(s, 6).flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    /// A downloaded photo of the group. The path must come from a message of that group and stay in its media folder.
    public func mediaData(group jid: String, message: WhatsAppMessage) throws -> Data? {
        guard message.kind == .photo, let p = message.mediaPath, WhatsAppGroup.isGroupJid(jid) else { return nil }
        // the message must belong to the group (re-checked, not trusted from the caller)
        let owned = try withDatabase { db in
            try rows(db, """
                SELECT i.ZMEDIALOCALPATH FROM ZWAMESSAGE m JOIN ZWACHATSESSION s ON s.Z_PK = m.ZCHATSESSION
                JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
                WHERE s.ZCONTACTJID = ?1 AND s.ZSESSIONTYPE = 1 AND m.ZSTANZAID = ?2 LIMIT 1
                """, bind: [jid, message.id]) { s in text(s, 0) }.first
        }
        guard owned == p else { return nil }
        let url = messageFolder.appendingPathComponent(p).standardizedFileURL
        guard url.path.hasPrefix(messageFolder.standardizedFileURL.path + "/Media/") else { return nil }
        return FileManager.default.contents(atPath: url.path)
    }

    /// Group-member names only; a name that is just a phone number is not passed on.
    func sanitizedName(_ s: String?) -> String {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return "" }
        return s.range(of: #"^[+0-9 ()\-]{6,}$"#, options: .regularExpression) != nil ? "" : s
    }

    // MARK: SQLite

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard isInstalled else { throw AppError("WhatsApp for Mac was not found on this Mac.") }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        defer { sqlite3_close_v2(db) }
        guard rc == SQLITE_OK, let db else {
            throw AppError("Can't read WhatsApp's data. Allow the app to access data from other apps (System Settings → Privacy & Security → App Management / Full Disk Access), then try again.")
        }
        sqlite3_busy_timeout(db, 3_000)
        return try body(db)
    }

    private func rows<T>(_ db: OpaquePointer, _ sql: String, bind: [Any], _ map: (OpaquePointer) -> T?) throws -> [T] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
            let msg = String(cString: sqlite3_errmsg(db))
            if msg.contains("authorization") || msg.contains("unable to open") {
                throw AppError("Can't read WhatsApp's data. Allow the app to access data from other apps (System Settings → Privacy & Security), then try again.")
            }
            throw AppError("This WhatsApp version stores its chats differently than expected (\(msg)).")
        }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, v) in bind.enumerated() {
            let n = Int32(i + 1)
            switch v {
            case let s as String: sqlite3_bind_text(st, n, s, -1, transient)
            case let d as Double: sqlite3_bind_double(st, n, d)
            default: sqlite3_bind_null(st, n)
            }
        }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw AppError("Reading WhatsApp failed (\(String(cString: sqlite3_errmsg(db)))).") }
            if let v = map(st) { out.append(v) }
        }
        return out
    }

    private func text(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard sqlite3_column_type(s, i) != SQLITE_NULL, let c = sqlite3_column_text(s, i) else { return nil }
        return String(cString: c)
    }

    /// Core Data dates: seconds since 2001-01-01.
    private func date(_ s: OpaquePointer, _ i: Int32) -> Date? {
        sqlite3_column_type(s, i) == SQLITE_NULL ? nil : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(s, i))
    }
}
#endif
