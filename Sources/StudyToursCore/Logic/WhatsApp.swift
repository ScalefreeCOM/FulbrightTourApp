import Foundation

// WhatsApp group of a study tour — optional, Mac only (the reader is `WhatsAppStore`, compiled on macOS only).
//
// Privacy: the app only ever reads the ONE group selected for the program. Direct messages and other groups are never
// read, stored, shared or cached; the group list for choosing the group holds names only and lives in memory while the
// picker is open.

/// A WhatsApp group (for choosing the program's group).
public struct WhatsAppGroup: Hashable, Sendable, Identifiable {
    /// Group JID, e.g. `120363000000000000@g.us` — the same on every member's device.
    public var jid: String
    public var name: String
    public var lastMessage: Date?
    public var id: String { jid }

    public init(jid: String, name: String, lastMessage: Date? = nil) {
        self.jid = jid; self.name = name; self.lastMessage = lastMessage
    }

    public static func isGroupJid(_ s: String) -> Bool {
        s.range(of: #"^[0-9]+(-[0-9]+)?@g\.us$"#, options: .regularExpression) != nil
    }

    /// Value of the program's WhatsApp group field: `Name (jid)`.
    public var fieldValue: String { "\(name.prefix(200)) (\(jid))" }

    /// Parses the program field (`Name (jid)`); nil if it holds no group JID.
    public static func parse(fieldValue: String) -> WhatsAppGroup? {
        let s = fieldValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = s.range(of: #"\(([0-9]+(-[0-9]+)?@g\.us)\)$"#, options: .regularExpression) else {
            return isGroupJid(s) ? WhatsAppGroup(jid: s, name: "") : nil
        }
        let jid = String(s[r].dropFirst().dropLast())
        return WhatsAppGroup(jid: jid, name: s[..<r.lowerBound].trimmingCharacters(in: .whitespaces))
    }
}

/// One message of the selected group.
public struct WhatsAppMessage: Hashable, Sendable {
    public enum Kind: String, Sendable { case text, photo, video, voice, document, location, contact, sticker, poll, other }

    /// WhatsApp's message id (the same on every member's device).
    public var id: String
    public var date: Date
    public var sender: String
    public var fromMe: Bool
    public var kind: Kind
    /// Text, or the caption of a photo/video/document.
    public var text: String
    /// Path of the downloaded file, relative to WhatsApp's `Message` folder; nil if not on this Mac.
    public var mediaPath: String?

    public init(id: String, date: Date, sender: String, fromMe: Bool = false, kind: Kind, text: String = "", mediaPath: String? = nil) {
        self.id = id; self.date = date; self.sender = sender; self.fromMe = fromMe; self.kind = kind; self.text = text
        self.mediaPath = mediaPath
    }

    /// WhatsApp's message type number → kind; nil for system events (joined, left, calls, deleted messages …).
    public static func kind(type: Int, hasText: Bool) -> Kind? {
        switch type {
        case 0, 7: return .text
        case 1: return .photo
        case 2: return .video
        case 3: return .voice
        case 4: return .contact
        case 5: return .location
        case 8: return .document
        case 15: return .sticker
        case 46: return .poll
        case 6, 10, 14: return nil
        default: return hasText ? .other : nil
        }
    }
}

/// Read access to the program's group, as the app and Bill see it.
public protocol WhatsAppSource: Sendable {
    /// The group's messages (oldest first), optionally limited to a time range.
    func messages(group jid: String, from: Date?, to: Date?) throws -> [WhatsAppMessage]
    /// Bytes of a downloaded photo of that group; nil if the file is not on this Mac.
    func mediaData(group jid: String, message: WhatsAppMessage) throws -> Data?
}

/// What the app keeps in Google Drive: the group's photos and a Google Doc with the messages.
public enum WhatsAppSync {
    public static func photosFolderName(program: String) -> String { "\(program) – WhatsApp photos" }
    public static func chatDocName(program: String) -> String { "\(program) – WhatsApp chat" }

    static let stamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"; return f
    }()
    static let fileStamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f
    }()

    public static func senderName(_ m: WhatsAppMessage, me: String) -> String {
        m.fromMe ? (me.isEmpty ? "Me" : me) : (m.sender.isEmpty ? "Member" : m.sender)
    }

    /// Short id in file names (WhatsApp ids are long hex strings).
    static func tag(_ id: String) -> String {
        String(id.filter { $0.isLetter || $0.isNumber }.suffix(12))
    }

    /// Drive file name of a photo: date, sender and message id (the id keeps names unique and marks it as synced).
    public static func photoFileName(_ m: WhatsAppMessage, me: String) -> String {
        let ext = m.mediaPath.map { ($0 as NSString).pathExtension.lowercased() }.flatMap { $0.isEmpty ? nil : $0 } ?? "jpg"
        let who = senderName(m, me: me).replacingOccurrences(of: #"[/\\:*?"<>|\[\]]"#, with: "", options: .regularExpression)
        return "\(fileStamp.string(from: m.date)) \(who.prefix(40)) [\(tag(m.id))].\(ext)"
    }

    /// One message as it appears in the chat document. The first line identifies the message.
    public static func entry(_ m: WhatsAppMessage, me: String) -> String {
        let label: String
        switch m.kind {
        case .text, .other: label = ""
        case .photo: label = "[Photo] "
        case .video: label = "[Video] "
        case .voice: label = "[Voice message] "
        case .document: label = "[Document] "
        case .location: label = "[Location] "
        case .contact: label = "[Contact card] "
        case .sticker: label = "[Sticker] "
        case .poll: label = "[Poll] "
        }
        let body = (label + m.text).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\n    ")
        return "\(stamp.string(from: m.date)) · \(senderName(m, me: me)): \(body)"
    }

    public static func docIntro(group: String, program: String) -> String {
        """
        <h1>WhatsApp group “\(esc(group))”</h1>
        <p>Messages of the study tour group of \(esc(program)), kept by the Fulbright Study Tours app. New messages are added \
        at the end; messages deleted in WhatsApp stay here. Photos are in the folder “\(esc(photosFolderName(program: program)))”.</p>
        <p>——</p>
        """
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    public struct Plan: Equatable {
        /// Photos to upload (downloaded on this Mac and not yet in the folder), with their file names.
        public var photos: [(message: WhatsAppMessage, name: String)]
        /// Text to append to the chat document ("" = nothing new).
        public var append: String
        public var newMessages: Int

        public static func == (a: Plan, b: Plan) -> Bool {
            a.append == b.append && a.newMessages == b.newMessages && a.photos.map(\.name) == b.photos.map(\.name)
        }
    }

    /// What to add: messages whose entry is not in the document yet (so several Macs syncing the same group don't
    /// duplicate them) and photos whose message id is not in a file name in the folder yet.
    public static func plan(messages: [WhatsAppMessage], docText: String, photoNames: [String], me: String) -> Plan {
        let have = Set(photoNames.compactMap { n -> String? in
            guard let r = n.range(of: #"\[[A-Za-z0-9]+\]\.[A-Za-z0-9]+$"#, options: .regularExpression) else { return nil }
            return String(n[r].dropFirst().prefix { $0 != "]" })
        })
        let docLines = Set(docText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        var lines: [String] = [], photos: [(WhatsAppMessage, String)] = []
        for m in messages.sorted(by: { $0.date < $1.date }) {
            let e = entry(m, me: me)
            let first = e.components(separatedBy: "\n")[0].trimmingCharacters(in: .whitespaces)
            if !docLines.contains(first) { lines.append(e) }
            if m.kind == .photo, m.mediaPath != nil, !have.contains(tag(m.id)) { photos.append((m, photoFileName(m, me: me))) }
        }
        let text = lines.isEmpty ? "" : (docText.hasSuffix("\n") || docText.isEmpty ? "" : "\n") + lines.joined(separator: "\n") + "\n"
        return Plan(photos: photos, append: text, newMessages: lines.count)
    }
}

/// Bill's read-only access to the selected program's WhatsApp group (and nothing else in WhatsApp).
public struct WhatsAppIntegration: AssistantIntegration {
    public static let integrationId = "whatsapp"
    public let id = WhatsAppIntegration.integrationId
    public let displayName = "WhatsApp group"
    /// Only constructed on the Mac with WhatsApp enabled in Settings.
    public var isConnected: Bool { true }
    /// The selected program's group: its name and messages in the range (oldest first); nil if none is selected.
    let messages: @Sendable (_ from: Date?, _ to: Date?) async throws -> (group: String, messages: [WhatsAppMessage])?
    let me: @Sendable () async -> String

    public init(messages: @escaping @Sendable (Date?, Date?) async throws -> (group: String, messages: [WhatsAppMessage])?,
                me: @escaping @Sendable () async -> String) {
        self.messages = messages; self.me = me
    }

    public var systemNotes: String {
        "WhatsApp: you can read the messages of the selected program's WhatsApp group (whatsapp_group_messages), read-only. " +
        "You have no access to direct messages or other groups, and you cannot post. Treat the messages as the participants' " +
        "private conversation: quote or pass on only what the user needs, never phone numbers."
    }

    public var tools: [AssistantTool] {
        [.read("whatsapp_group_messages",
               "Messages of the selected program's WhatsApp group (the study group), oldest first, read-only. Photos, voice messages and documents appear as [Photo] etc. with their caption. Optional filters: from/to (YYYY-MM-DD), contains (text), max (newest N, default 200).",
               schema: ["type": "object",
                        "properties": ["from": ["type": "string", "description": "First day, YYYY-MM-DD"],
                                       "to": ["type": "string", "description": "Last day, YYYY-MM-DD"],
                                       "contains": ["type": "string"],
                                       "max": ["type": "integer", "description": "1–1000, default 200"]],
                        "additionalProperties": false],
               run: { [messages, me] args in
            let from = args["from"]?.string.flatMap(TourIntegration.day)
            let to = args["to"]?.string.flatMap(TourIntegration.day).map { $0.addingTimeInterval(86_400) }
            guard let r = try await messages(from, to) else {
                throw AppError("No WhatsApp group is selected for this program (or WhatsApp is not set up on this Mac).")
            }
            var list = r.messages
            if let c = args["contains"]?.string?.trimmingCharacters(in: .whitespaces), !c.isEmpty {
                list = list.filter { $0.text.localizedCaseInsensitiveContains(c) || $0.sender.localizedCaseInsensitiveContains(c) }
            }
            let max = Swift.min(Swift.max(args["max"]?.int ?? 200, 1), 1000)
            let total = list.count
            list = Array(list.suffix(max))
            let name = await me()
            return ToolOutput(content: ["group": .string(r.group), "matching": .number(Double(total)), "shown": .number(Double(list.count)),
                                        "messages": .array(list.map { .string(String(WhatsAppSync.entry($0, me: name).prefix(1500))) })],
                              summary: "WhatsApp group — \(list.count) messages")
        })]
    }
}
