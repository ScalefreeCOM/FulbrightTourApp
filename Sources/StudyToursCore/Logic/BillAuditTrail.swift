import Foundation

/// Audit trail of Bill's chats: every prompt and every answer becomes a completed Task (activity) on the program
/// (Campaign) selected when the prompt was sent, so the history is kept in the database. Bill may not change or
/// delete these Tasks. Written in order, one at a time; a failure never stops the chat.
public enum BillAudit {

    /// Subjects of audit Tasks start with this; it is how they are recognised (and protected from Bill).
    public static let subjectPrefix = "Bill ·"
    /// Salesforce's limit for Task.Description is 32,000 characters.
    static let descriptionLimit = 31_000

    public enum Kind: String, Sendable { case prompt = "Prompt", answer = "Answer" }

    /// One prompt or answer, ready to be written.
    public struct Entry: Sendable, Equatable {
        public var kind: Kind
        public var text: String
        public var programId: String
        public var programName: String
        public var chatId: UUID
        public var provider: String
        public var userName: String?
        /// Answers: the tool calls Bill made for it ("Queried Opportunity — 12 records").
        public var actions: [String]
        /// Answers: how the answer ended if not normally ("stopped by the user", an error).
        public var note: String?
        public var date: Date

        public init(kind: Kind, text: String, programId: String, programName: String, chatId: UUID, provider: String,
                    userName: String? = nil, actions: [String] = [], note: String? = nil, date: Date = Date()) {
            self.kind = kind; self.text = text; self.programId = programId; self.programName = programName
            self.chatId = chatId; self.provider = provider; self.userName = userName; self.actions = actions
            self.note = note; self.date = date
        }
    }

    public static func isAuditSubject(_ subject: String?) -> Bool {
        (subject ?? "").hasPrefix(subjectPrefix)
    }

    /// "Bill · Prompt: Which host visits …" (at most 255 characters, one line).
    public static func subject(_ e: Entry) -> String {
        let firstLine = e.text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let head = "\(subjectPrefix) \(e.kind.rawValue)"
        let s = firstLine.isEmpty ? head : "\(head): \(firstLine)"
        return s.count <= 255 ? s : String(s.prefix(254)) + "…"
    }

    public static func description(_ e: Entry) -> String {
        let iso = ISO8601DateFormatter()
        var footer = "\n\n—\n"
        if let n = e.note, !n.isEmpty { footer += "Note: \(n)\n" }
        if !e.actions.isEmpty { footer += "Actions:\n" + e.actions.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        footer += "\(e.kind == .prompt ? "Asked by" : "Answered for"): \(e.userName ?? "unknown user") · "
        footer += "AI: \(e.provider) · Chat: \(e.chatId.uuidString) · \(iso.string(from: e.date))\n"
        footer += "Recorded by the Fulbright Study Tours app (Bill audit trail)."
        let room = descriptionLimit - footer.count
        let body = e.text.isEmpty ? "(no text)" : e.text
        let text = body.count <= room ? body : String(body.prefix(max(0, room - 40))) + "\n[… shortened to fit Salesforce]"
        return text + footer
    }

    /// The Task's fields: completed, linked to the program, dated today.
    public static func taskFields(_ e: Entry) -> [String: String] {
        ["WhatId": e.programId,
         "Subject": subject(e),
         "Description": description(e),
         "Status": F.completed,
         "Priority": F.priority,
         "ActivityDate": Dates.iso(e.date)]
    }
}

/// Writes audit entries one after the other, so a prompt is always recorded before its answer.
public actor BillAuditWriter {
    public typealias Write = @Sendable ([String: String]) async throws -> Void
    private let write: Write
    private var tail: Task<Void, Never>?
    private let onError: @Sendable (String) -> Void

    public init(write: @escaping Write, onError: @escaping @Sendable (String) -> Void) {
        self.write = write; self.onError = onError
    }

    /// Queues the entry; returns at once.
    public func record(_ e: BillAudit.Entry) {
        let previous = tail, write = write, onError = onError
        tail = Task {
            await previous?.value
            do { try await write(BillAudit.taskFields(e)) }
            catch { onError("\(e.kind.rawValue) not saved to the program's history: \(error.localizedDescription)") }
        }
    }

    /// Waits until everything queued so far is written (for tests).
    public func flush() async { await tail?.value }
}
