import Foundation

/// Local audit trail of what Bill did: one JSON line per tool call, approval decision, result and error, in
/// `~/Library/Application Support/FulbrightStudyTours/assistant-log.jsonl`. Values pass through the same
/// sanitizer as everything sent to the model.
public actor AssistantLog {

    public enum Event: String, Codable, Sendable {
        case toolCall, plan, decision, result, error
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var time: Date
        public var user: String
        public var chatId: UUID
        public var event: Event
        public var tool: String
        public var arguments: String?
        public var summary: String?
        public var decision: ApprovalDecision?

        public init(time: Date = Date(), user: String, chatId: UUID, event: Event, tool: String,
                    arguments: String? = nil, summary: String? = nil, decision: ApprovalDecision? = nil) {
            self.time = time; self.user = user; self.chatId = chatId; self.event = event; self.tool = tool
            self.arguments = arguments; self.summary = summary; self.decision = decision
        }
    }

    public static var defaultURL: URL { Store.directory.appendingPathComponent("assistant-log.jsonl") }

    public let url: URL
    private let user: String
    private let encoder: JSONEncoder

    public init(url: URL = AssistantLog.defaultURL, user: String = NSUserName()) {
        self.url = url
        self.user = user
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder = e
    }

    public func record(chatId: UUID, _ event: Event, tool: String, arguments: String? = nil,
                       summary: String? = nil, decision: ApprovalDecision? = nil) {
        append(Entry(user: user, chatId: chatId, event: event, tool: tool,
                     arguments: arguments, summary: summary, decision: decision))
    }

    public func append(_ entry: Entry) {
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
    }

    /// All entries (for tests and a future log viewer). Unreadable lines are skipped.
    public func entries() -> [Entry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { try? d.decode(Entry.self, from: Data($0.utf8)) }
    }
}
