import Foundation

/// One of Bill's conversations: what is sent to the AI, what the pane shows, and the file it is kept in.
/// No UI here, so the rules (context notes, restored chats, what is visible) are unit-tested.
public struct BillConversation: Codable, Equatable, Sendable {

    /// One tool call as the window shows it ("Queried Opportunity — 12 records").
    public struct ToolActivity: Codable, Equatable, Sendable {
        public var name: String
        public var summary: String
        public var links: [ToolLink]
        public var isError: Bool
        public var finished: Bool
    }

    /// One row of the chat view.
    public enum Item: Identifiable, Equatable, Sendable {
        case user(id: String, text: String)
        case bill(id: String, text: String)
        case tool(id: String, ToolActivity)

        public var id: String {
            switch self {
            case let .user(id, _), let .bill(id, _), let .tool(id, _): return id
            }
        }
    }

    public var id = UUID()
    /// Exactly what is sent to Claude (context notes included). Never trimmed or edited.
    public var messages: [AssistantMessage] = []
    /// The last context note added, so a new one is only added when something changed.
    public var lastContext: String?
    public var tokens = 0
    /// Tool call id → what happened.
    public var activities: [String: ToolActivity] = [:]
    /// Ids of the optional integrations this conversation was started with (nil in chats saved before there
    /// were any = none). Fixed for the conversation, so the tool list stays the same.
    public var optionalIntegrations: [String]?
    /// For the history list: the chat's title (from the first prompt), the program it started with, and when it
    /// was created and last changed. Optional, so chats saved before there was a history still load.
    public var title: String?
    public var programName: String?
    public var created: Date?
    public var updated: Date?

    /// The title shown in the history: the stored one, else the first prompt.
    public var displayTitle: String {
        if let t = title, !t.isEmpty { return t }
        let first = messages.first { $0.role == .user && !$0.text.isEmpty }?.text ?? ""
        return Self.title(from: first)
    }

    /// First line of a prompt, at most 60 characters.
    public static func title(from prompt: String) -> String {
        let line = prompt.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if line.isEmpty { return "New chat" }
        return line.count <= 60 ? line : String(line.prefix(59)).trimmingCharacters(in: .whitespaces) + "…"
    }

    public init(optionalIntegrations: [String] = []) { self.optionalIntegrations = optionalIntegrations }

    public var isEmpty: Bool { !messages.contains { $0.role != .system } }

    // MARK: Building the conversation

    /// Adds the context note when it differs from the last one, then the user's message.
    public mutating func addUserMessage(_ text: String, context: String) {
        if context != lastContext {
            messages.append(.context(context))
            lastContext = context
        }
        messages.append(.user(text))
    }

    /// Applies what the engine reports while Bill answers.
    public mutating func apply(_ event: ChatEvent) {
        switch event {
        case .message(let m):
            messages.append(m)
        case let .toolStarted(id, name):
            activities[id] = ToolActivity(name: name, summary: Self.runningLabel(name), links: [], isError: false, finished: false)
        case let .toolFinished(id, name, summary, links, isError):
            activities[id] = ToolActivity(name: name, summary: summary, links: links, isError: isError, finished: true)
        case .textDelta:
            break
        }
    }

    /// What Bill answered after message `index` (the user's prompt): his text, and the tool calls with what
    /// came of them — for the audit trail.
    public func answer(after index: Int) -> (text: String, actions: [String]) {
        guard index + 1 < messages.count else { return ("", []) }
        var texts: [String] = [], actions: [String] = []
        for m in messages[(index + 1)...] where m.role == .assistant {
            let t = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { texts.append(t) }
            for c in m.toolCalls {
                let a = activities[c.id]
                actions.append("\(c.name): \(a?.summary ?? "no result")\(a?.isError == true ? " (failed)" : "")")
            }
        }
        return (texts.joined(separator: "\n\n"), actions)
    }

    static func runningLabel(_ tool: String) -> String { "Working: \(tool.replacingOccurrences(of: "_", with: " "))…" }

    /// After the app quit mid-answer: answers tool calls that never got a result, so the history stays valid.
    /// Returns whether anything was added.
    @discardableResult
    public mutating func closeOpenToolCalls() -> Bool {
        var answered = Set<String>()
        for m in messages {
            for p in m.parts { if case let .toolResult(id, _, _) = p { answered.insert(id) } }
        }
        guard let last = messages.last(where: { $0.role == .assistant }) else { return false }
        let open = last.toolCalls.filter { !answered.contains($0.id) }
        guard !open.isEmpty else { return false }
        messages.append(AssistantMessage(role: .user, parts: open.map {
            .toolResult(id: $0.id, content: #"{"error":"The app was closed before this ran. Nothing was changed."}"#, isError: true)
        }))
        for c in open {
            activities[c.id] = ToolActivity(name: c.name, summary: "Not run: the app was closed", links: [], isError: true, finished: true)
        }
        return true
    }

    // MARK: What the window shows

    /// User messages, Bill's text and one line per tool call; context notes and raw tool results are hidden.
    public var items: [Item] {
        var out: [Item] = []
        for m in messages {
            switch m.role {
            case .system:
                continue
            case .user:
                let text = m.text
                if !text.isEmpty { out.append(.user(id: m.id.uuidString, text: text)) }
            case .assistant:
                var text = ""
                func flush(_ suffix: Int) {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        out.append(.bill(id: "\(m.id.uuidString)-\(suffix)", text: text))
                    }
                    text = ""
                }
                for (i, p) in m.parts.enumerated() {
                    switch p {
                    case .text(let t): text += t
                    case let .toolCall(id, name, _):
                        flush(i)
                        out.append(.tool(id: id, activities[id] ?? ToolActivity(name: name, summary: name, links: [], isError: false, finished: true)))
                    default: break
                    }
                }
                flush(m.parts.count)
            }
        }
        return out
    }

    // MARK: File

    public static var defaultURL: URL { Store.directory.appendingPathComponent("bill-chat.json") }

    /// The saved conversation, with open tool calls closed; nil if there is none or it can't be read.
    public static func load(from url: URL = defaultURL) -> BillConversation? {
        guard let data = try? Data(contentsOf: url), var c = try? JSONDecoder().decode(BillConversation.self, from: data) else {
            return nil
        }
        c.closeOpenToolCalls()
        return c
    }

    /// Writes atomically, readable only by the user.
    public func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func delete(at url: URL = defaultURL) {
        try? FileManager.default.removeItem(at: url)
    }
}

extension BillPersona {
    /// The phase the tour is in: the first phase with open tasks (nil if there are no tasks).
    public static func currentPhase(of tasks: [TaskItem]) -> PhaseID? {
        guard !tasks.isEmpty else { return nil }
        return PhaseID.allCases.first { p in tasks.contains { $0.phase == p && !$0.done } } ?? PhaseID.allCases.last
    }
}
