import Foundation

/// Bill's chat history: one JSON file per conversation. By default in iCloud Drive
/// (`Fulbright Study Tours/Bill Chats`), so the history follows the user's Apple ID to their other Macs; without
/// iCloud Drive in the app's own folder. Chats are the user's own: nothing here is shared with the team (the team's
/// record is the audit trail in Salesforce).
public struct BillChatStore: Sendable {

    /// One row of the history list.
    public struct Summary: Identifiable, Equatable, Sendable {
        public var id: UUID
        public var title: String
        public var programName: String?
        public var updated: Date
    }

    public let directory: URL
    /// Whether `directory` is in iCloud Drive.
    public let syncsWithICloud: Bool

    public init(directory: URL, syncsWithICloud: Bool = false) {
        self.directory = directory
        self.syncsWithICloud = syncsWithICloud
    }

    /// iCloud Drive if it is set up on this Mac, else the app's folder. Screenshot runs use their empty folder.
    public static func standard() -> BillChatStore {
        if let o = Store.directoryOverride { return BillChatStore(directory: o.appendingPathComponent("Bill Chats", isDirectory: true)) }
        #if os(macOS)
        // The Mac reads iCloud Drive's folder directly; iPadOS apps cannot, so the iPad keeps chats in the app's folder.
        let iCloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: iCloud.path, isDirectory: &isDir), isDir.boolValue {
            return BillChatStore(directory: iCloud.appendingPathComponent("Fulbright Study Tours/Bill Chats", isDirectory: true),
                                 syncsWithICloud: true)
        }
        #endif
        return BillChatStore(directory: Store.directory.appendingPathComponent("Bill Chats", isDirectory: true))
    }

    func url(for id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }

    // MARK: Reading

    /// Only the fields the list needs (the rest of the file is skipped).
    private struct Header: Decodable {
        var id: UUID
        var title: String?
        var programName: String?
        var updated: Date?
        var created: Date?
        var messages: [AssistantMessage]
    }

    /// Saved chats, newest first. Files iCloud has not downloaded yet are requested and appear on a later call.
    public func list() -> [Summary] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        var out: [Summary] = []
        for name in names {
            // ".<id>.json.icloud": a placeholder for a chat saved on another Mac
            if name.hasPrefix("."), name.hasSuffix(".json.icloud") {
                let real = directory.appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                try? fm.startDownloadingUbiquitousItem(at: real)
                continue
            }
            guard name.hasSuffix(".json"), UUID(uuidString: String(name.dropLast(5))) != nil,
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let h = try? JSONDecoder().decode(Header.self, from: data),
                  h.messages.contains(where: { $0.role == .user }) else { continue }
            let first = h.messages.first { $0.role == .user && !$0.text.isEmpty }?.text ?? ""
            let date = h.updated ?? h.created ?? h.messages.last?.date ?? .distantPast
            out.append(Summary(id: h.id, title: (h.title?.isEmpty == false ? h.title! : BillConversation.title(from: first)),
                               programName: h.programName, updated: date))
        }
        return out.sorted { $0.updated > $1.updated }
    }

    /// A saved chat, with tool calls that never finished closed; nil if it can't be read.
    public func load(_ id: UUID) -> BillConversation? {
        BillConversation.load(from: url(for: id))
    }

    // MARK: Writing

    /// Saves a chat that has at least one prompt (empty chats are not kept).
    public func save(_ c: BillConversation) throws {
        guard !c.isEmpty else { return }
        try c.save(to: url(for: c.id))
    }

    /// Removes a chat from the history (the user's own action; Bill has no access to it).
    public func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    // MARK: Grouping

    /// History section for a chat: Today, Yesterday, Previous 7 Days, Previous 30 Days, or month and year.
    public static func section(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "Yesterday" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days < 7 { return "Previous 7 Days" }
        if days < 30 { return "Previous 30 Days" }
        let f = DateFormatter()
        f.calendar = calendar
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "MMMM" : "MMMM yyyy"
        return f.string(from: date)
    }

    /// Chats matching a search (title, program or any text of the conversation), newest first.
    public func search(_ query: String, in summaries: [Summary]) -> [Summary] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return summaries }
        return summaries.filter { s in
            if s.title.lowercased().contains(q) || (s.programName ?? "").lowercased().contains(q) { return true }
            guard let c = load(s.id) else { return false }
            return c.messages.contains { $0.role != .system && $0.text.lowercased().contains(q) }
        }
    }
}
