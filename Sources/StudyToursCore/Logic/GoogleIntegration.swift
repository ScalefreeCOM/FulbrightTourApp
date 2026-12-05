import Foundation

// Bill's Google tools: Drive/Docs ("google") and Gmail ("gmail"). Both use the app's Google connection.
// Reading is open; creating a Doc is limited to the program's Drive folder; sending mail is a change like any other
// (read-only switch, approval card showing the whole email).

// MARK: - API surface

/// The Google calls the integrations need. `GoogleClient` implements it; tests use a fake.
public protocol GoogleAPI: Sendable {
    /// `{id, name, mimeType, parents, webViewLink, trashed}`.
    func fileMetadata(_ id: String) async throws -> JSONValue
    /// Files directly inside a folder (not trashed): `{id, name, mimeType, modifiedTime, webViewLink}`.
    func listFolder(_ id: String) async throws -> [JSONValue]
    func documentText(_ id: String) async throws -> String
    /// Creates a Google Doc from HTML in `parent`; returns its id.
    func createDocument(title: String, html: String, parent: String) async throws -> String
    /// Matching messages, headers and snippet only, newest first.
    func searchMail(query: String, max: Int) async throws -> [MailMessage]
    func mailMessage(_ id: String) async throws -> MailMessage
    /// Sends from the signed-in account (with the user's signature); returns the Gmail message id.
    func sendMail(_ mail: OutgoingMail) async throws -> String
    /// Files whose name contains `name` (any folder the account can see), most recently modified first:
    /// `{id, name, mimeType, modifiedTime, webViewLink}`. `mimeType` nil = any type.
    func searchFiles(name: String, mimeType: String?, max: Int) async throws -> [JSONValue]
    /// Title and the text of each slide of a Google Slides presentation.
    func presentationText(_ id: String) async throws -> (title: String, slides: [String])
    /// Open (unresolved) comments on a file, "Author: text".
    func comments(_ id: String) async throws -> [String]
    /// Events of a calendar between two dates (single events, by start time): Calendar API event objects.
    func calendarEvents(calendarId: String, from: Date, to: Date) async throws -> [JSONValue]
    /// The newest messages of a Google Chat space, oldest first.
    func teamChatMessages(space: String, max: Int) async throws -> [ChatMessage]
    /// Posts a message to a Google Chat space as the signed-in user.
    func postTeamChat(space: String, text: String) async throws
}

/// Calls not every fake needs (tests): unavailable unless implemented.
public extension GoogleAPI {
    func searchFiles(name: String, mimeType: String?, max: Int) async throws -> [JSONValue] { throw AppError("Not available.") }
    func presentationText(_ id: String) async throws -> (title: String, slides: [String]) { throw AppError("Not available.") }
    func comments(_ id: String) async throws -> [String] { throw AppError("Not available.") }
    func calendarEvents(calendarId: String, from: Date, to: Date) async throws -> [JSONValue] { throw AppError("Not available.") }
    func teamChatMessages(space: String, max: Int) async throws -> [ChatMessage] { throw AppError("Not available.") }
    func postTeamChat(space: String, text: String) async throws { throw AppError("Not available.") }
}

public struct OutgoingMail: Sendable, Equatable {
    public var to: [String]
    public var cc: [String]
    public var subject: String
    public var body: String
    public var threadId: String?
    public var inReplyTo: String?
    public var references: String?
}

extension GoogleClient: GoogleAPI {
    public func fileMetadata(_ id: String) async throws -> JSONValue {
        JSONValue(any: try await call("GET", "https://www.googleapis.com/drive/v3/files/\(id)?supportsAllDrives=true&fields=id,name,mimeType,parents,webViewLink,trashed"))
    }

    public func listFolder(_ id: String) async throws -> [JSONValue] {
        var out: [JSONValue] = [], pageToken: String?
        repeat {
            var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            c.queryItems = [.init(name: "q", value: "'\(id)' in parents and trashed = false"),
                            .init(name: "fields", value: "nextPageToken,files(id,name,mimeType,modifiedTime,webViewLink)"),
                            .init(name: "orderBy", value: "folder,name"), .init(name: "pageSize", value: "200"),
                            .init(name: "supportsAllDrives", value: "true"), .init(name: "includeItemsFromAllDrives", value: "true")]
            if let pageToken { c.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
            let r = JSONValue(any: try await call("GET", c.url!.absoluteString.replacingOccurrences(of: "+", with: "%2B")))
            out += r["files"]?.array ?? []
            pageToken = r["nextPageToken"]?.string
        } while pageToken != nil && out.count < 1000
        return out
    }

    public func documentText(_ id: String) async throws -> String { try await documentText(id: id) }

    public func createDocument(title: String, html: String, parent: String) async throws -> String {
        let id = try await upload(name: title, data: Data(html.utf8), mimeType: "text/html", parent: parent,
                                  convertTo: "application/vnd.google-apps.document")
        guard !id.isEmpty else { throw AppError("Google Drive did not return the new document.") }
        return id
    }

    public func searchMail(query: String, max: Int) async throws -> [MailMessage] {
        try await listMessageHeaders(query: query, max: max)
    }

    public func mailMessage(_ id: String) async throws -> MailMessage { try await message(id) }

    public func searchFiles(name: String, mimeType: String?, max: Int) async throws -> [JSONValue] {
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        var q = "name contains '\(escaped)' and trashed = false"
        if let mimeType { q += " and mimeType = '\(mimeType)'" }
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [.init(name: "q", value: q), .init(name: "orderBy", value: "modifiedTime desc"),
                        .init(name: "pageSize", value: String(max)),
                        .init(name: "fields", value: "files(id,name,mimeType,modifiedTime,webViewLink)"),
                        .init(name: "supportsAllDrives", value: "true"), .init(name: "includeItemsFromAllDrives", value: "true")]
        let r = JSONValue(any: try await call("GET", c.url!.absoluteString.replacingOccurrences(of: "+", with: "%2B")))
        return r["files"]?.array ?? []
    }

    public func presentationText(_ id: String) async throws -> (title: String, slides: [String]) {
        GoogleIds.slidesText(JSONValue(any: try await presentation(id)))
    }

    public func comments(_ id: String) async throws -> [String] { try await openComments(id) }

    public func calendarEvents(calendarId: String, from: Date, to: Date) async throws -> [JSONValue] {
        let f = ISO8601DateFormatter()
        var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(GoogleClient.q(calendarId))/events")!
        c.queryItems = [.init(name: "timeMin", value: f.string(from: from)), .init(name: "timeMax", value: f.string(from: to)),
                        .init(name: "singleEvents", value: "true"), .init(name: "orderBy", value: "startTime"),
                        .init(name: "maxResults", value: "250")]
        let r = JSONValue(any: try await call("GET", c.url!.absoluteString.replacingOccurrences(of: "+", with: "%2B")))
        return r["items"]?.array ?? []
    }

    public func teamChatMessages(space: String, max: Int) async throws -> [ChatMessage] {
        try await chatMessages(space: space, max: max)
    }

    public func postTeamChat(space: String, text: String) async throws {
        try await postChatMessage(space: space, text: text)
    }

    public func sendMail(_ m: OutgoingMail) async throws -> String {
        let body = Assistant.withFooter(m.body, signature: (try? await gmailSignature()) ?? "")
        let raw = MailComposer.raw(to: m.to.joined(separator: ", "), cc: m.cc, subject: m.subject, body: body, attachments: [],
                                   inReplyTo: m.inReplyTo, references: m.references)
        return try await send(raw: raw, threadId: m.threadId)
    }
}

// MARK: - Ids and text helpers

public enum GoogleIds {
    /// A Drive file or folder id from an id or a Drive/Docs URL; nil if none is recognisable.
    public static func fileId(from s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if isValid(s) { return s }
        for p in [#"/d/([A-Za-z0-9_-]+)"#, #"/folders/([A-Za-z0-9_-]+)"#, #"[?&]id=([A-Za-z0-9_-]+)"#] {
            if let m = s.firstMatch(of: try! Regex(p)), let g = m.output[1].substring, isValid(String(g)) { return String(g) }
        }
        return nil
    }

    /// Drive ids: letters, digits, "-" and "_" (safe inside a Drive query).
    public static func isValid(_ s: String) -> Bool {
        s.count >= 10 && s.count <= 100 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Gmail message ids are hexadecimal.
    public static func isValidMessageId(_ s: String) -> Bool { !s.isEmpty && s.count <= 32 && s.allSatisfy(\.isHexDigit) }

    public static func isEmail(_ s: String) -> Bool {
        s.range(of: #"^[^\s@<>,;"'()\[\]]+@[^\s@<>,;"'()\[\]]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil
    }

    static let folderType = "application/vnd.google-apps.folder"
    static let docType = "application/vnd.google-apps.document"

    /// Title and per-slide text of a Slides API presentation (shapes and table cells).
    static func slidesText(_ p: JSONValue) -> (title: String, slides: [String]) {
        func text(_ t: JSONValue?) -> String {
            (t?["textElements"]?.array ?? []).compactMap { $0["textRun"]?["content"]?.string }.joined()
        }
        let slides = (p["slides"]?.array ?? []).map { slide -> String in
            (slide["pageElements"]?.array ?? []).flatMap { e -> [String] in
                var parts = [text(e["shape"]?["text"])]
                for row in e["table"]?["tableRows"]?.array ?? [] {
                    parts.append((row["tableCells"]?.array ?? []).map { text($0["text"]).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .joined(separator: " | "))
                }
                return parts
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return (p["title"]?.string ?? "", slides)
    }

    static let mimeTypes: [String: String] = [
        "document": docType, "spreadsheet": "application/vnd.google-apps.spreadsheet",
        "presentation": "application/vnd.google-apps.presentation", "form": "application/vnd.google-apps.form",
        "folder": folderType, "pdf": "application/pdf",
    ]

    static func kind(_ mime: String?) -> String {
        switch mime {
        case folderType: return "folder"
        case docType: return "document"
        case "application/vnd.google-apps.spreadsheet": return "spreadsheet"
        case "application/vnd.google-apps.presentation": return "presentation"
        case "application/vnd.google-apps.form": return "form"
        case "application/pdf": return "pdf"
        default: return mime ?? "file"
        }
    }
}

/// Just enough Markdown for documents Bill writes: headings, paragraphs, lists, bold, italics, links.
public enum SimpleMarkdown {
    public static func html(_ md: String) -> String {
        var out: [String] = []
        var paragraph: [String] = []
        var list: String?   // "ul" / "ol"
        func flushParagraph() {
            if !paragraph.isEmpty { out.append("<p>\(paragraph.map(inline).joined(separator: "<br>"))</p>"); paragraph = [] }
        }
        func closeList() { if let l = list { out.append("</\(l)>"); list = nil } }
        for raw in md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flushParagraph(); closeList(); continue }
            if let m = line.firstMatch(of: heading), let hashes = m.output[1].substring, let text = m.output[2].substring {
                flushParagraph(); closeList()
                out.append("<h\(hashes.count)>\(inline(String(text)))</h\(hashes.count)>")
            } else if let m = line.firstMatch(of: bullet), let text = m.output[1].substring {
                flushParagraph()
                if list != "ul" { closeList(); out.append("<ul>"); list = "ul" }
                out.append("<li>\(inline(String(text)))</li>")
            } else if let m = line.firstMatch(of: numbered), let text = m.output[1].substring {
                flushParagraph()
                if list != "ol" { closeList(); out.append("<ol>"); list = "ol" }
                out.append("<li>\(inline(String(text)))</li>")
            } else {
                closeList()
                paragraph.append(line)
            }
        }
        flushParagraph(); closeList()
        return "<html><body>\(out.joined(separator: "\n"))</body></html>"
    }

    private static let heading = try! Regex(#"^(#{1,6})\s+(.*)$"#)
    private static let bullet = try! Regex(#"^[-*•]\s+(.*)$"#)
    private static let numbered = try! Regex(#"^\d+[.)]\s+(.*)$"#)

    static func inline(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        return t
            .replacingOccurrences(of: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#, with: "<a href=\"$2\">$1</a>", options: .regularExpression)
            .replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "<b>$1</b>", options: .regularExpression)
            .replacingOccurrences(of: #"(?<![*\w])\*([^*]+)\*(?![*\w])"#, with: "<i>$1</i>", options: .regularExpression)
    }
}

// MARK: - Drive and Docs

public struct GoogleDriveIntegration: AssistantIntegration {
    public let id = "google"
    public let displayName = "Google Drive"
    let api: any GoogleAPI
    let connected: @Sendable () -> Bool
    /// Folders above the program folder that are checked when deciding whether a file is inside it.
    static let maxDepth = 25
    static let maxDocumentCharacters = 200_000

    public init(api: any GoogleAPI, isConnected: @escaping @Sendable () -> Bool) {
        self.api = api; self.connected = isConnected
    }

    public var isConnected: Bool { connected() }

    public var systemNotes: String {
        """
        Google Drive: every program has a Drive folder (the program's "Drive folder" field in Salesforce); its \
        subfolders hold letters, agendas and reports. Files and folders are given by id or by Drive/Docs URL. \
        google_list_folder without a folder lists the selected program's folder; google_search_files finds files \
        by name anywhere the account can see. google_read_doc reads a Google Doc, google_read_slides a Slides \
        presentation (e.g. the tour's agenda slides, the program's "agenda" field), google_doc_comments the open \
        review comments on a file. New documents can only be created in the selected program's folder or a \
        subfolder of it.
        """
    }

    public var tools: [AssistantTool] { [listTool, searchTool, readTool, slidesTool, commentsTool, createDocTool] }

    var searchTool: AssistantTool {
        .read("google_search_files",
              "Finds Drive files by (part of their) name, most recently modified first. Optionally only one kind: document, spreadsheet, presentation, form, folder or pdf.",
              schema: ["type": "object",
                       "properties": ["name": ["type": "string", "description": "Text the file name contains"],
                                      "kind": ["type": "string", "enum": .array(GoogleIds.mimeTypes.keys.sorted().map { .string($0) })],
                                      "max": ["type": "integer", "description": "1–50, default 20"]],
                       "required": ["name"], "additionalProperties": false],
              run: { [api] args in
                  let name = (args["name"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                  guard !name.isEmpty, name.count <= 100 else { throw AppError("Give part of the file name (at most 100 characters).") }
                  let kind = args["kind"]?.string
                  if let kind, GoogleIds.mimeTypes[kind] == nil { throw AppError("Unknown kind \(kind).") }
                  let max = Swift.min(Swift.max(args["max"]?.int ?? 20, 1), 50)
                  let files = try await api.searchFiles(name: name, mimeType: kind.flatMap { GoogleIds.mimeTypes[$0] }, max: max)
                  let rows: [JSONValue] = files.map {
                      ["name": $0["name"] ?? .null, "kind": .string(GoogleIds.kind($0["mimeType"]?.string)), "id": $0["id"] ?? .null,
                       "modified": $0["modifiedTime"] ?? .null, "url": $0["webViewLink"] ?? .null]
                  }
                  return ToolOutput(content: ["files": .array(rows)],
                                    summary: "Searched Drive for “\(name)” — \(files.count) file\(files.count == 1 ? "" : "s")",
                                    links: files.prefix(5).compactMap { f in f["webViewLink"]?.string.map { ToolLink(title: f["name"]?.string ?? "file", url: $0) } })
              })
    }

    var slidesTool: AssistantTool {
        .read("google_read_slides",
              "Returns the text of each slide of a Google Slides presentation (by id or URL), e.g. the tour's agenda slides.",
              schema: ["type": "object",
                       "properties": ["file": ["type": "string", "description": "Presentation id or URL"]],
                       "required": ["file"], "additionalProperties": false],
              run: { [api] args in
                  guard let id = GoogleIds.fileId(from: args["file"]?.string) else { throw AppError("Not a Google Slides id or URL.") }
                  let meta = try await api.fileMetadata(id)
                  guard meta["mimeType"]?.string == GoogleIds.mimeTypes["presentation"] else {
                      throw AppError("\(meta["name"]?.string ?? id) is a \(GoogleIds.kind(meta["mimeType"]?.string)), not a presentation.")
                  }
                  let p = try await api.presentationText(id)
                  let name = meta["name"]?.string ?? p.title
                  let slides: [JSONValue] = p.slides.enumerated().map { ["slide": .number(Double($0.offset + 1)), "text": .string($0.element)] }
                  return ToolOutput(content: ["title": .string(name), "slides": .array(slides)],
                                    summary: "Read “\(name)” — \(p.slides.count) slides",
                                    links: meta["webViewLink"]?.string.map { [ToolLink(title: name, url: $0)] } ?? [])
              })
    }

    var commentsTool: AssistantTool {
        .read("google_doc_comments",
              "Lists the open (unresolved) review comments on a Drive file (by id or URL), with their authors.",
              schema: ["type": "object",
                       "properties": ["file": ["type": "string", "description": "File id or URL"]],
                       "required": ["file"], "additionalProperties": false],
              run: { [api] args in
                  guard let id = GoogleIds.fileId(from: args["file"]?.string) else { throw AppError("Not a Drive file id or URL.") }
                  let meta = try await api.fileMetadata(id)
                  let c = try await api.comments(id)
                  let name = meta["name"]?.string ?? id
                  return ToolOutput(content: ["file": .string(name), "openComments": .array(c.map { .string($0) })],
                                    summary: "Open comments on “\(name)” — \(c.count)",
                                    links: meta["webViewLink"]?.string.map { [ToolLink(title: name, url: $0)] } ?? [])
              })
    }

    var listTool: AssistantTool {
        .read("google_list_folder",
              "Lists the files and subfolders of a Drive folder (name, kind, id, link). Without a folder, lists the selected program's Drive folder.",
              schema: ["type": "object",
                       "properties": ["folder": ["type": "string", "description": "Folder id or URL (optional)"]],
                       "additionalProperties": false],
              scopedRun: { [api] args, scope in
                  let given = args["folder"]?.string
                  let folder: String
                  if let given, !given.isEmpty {
                      guard let id = GoogleIds.fileId(from: given) else { throw AppError("Not a Drive folder id or URL: \(given)") }
                      folder = id
                  } else {
                      guard let id = GoogleIds.fileId(from: scope?.driveFolderId) else {
                          throw AppError(scope == nil ? "No program is selected; give a folder." : "The selected program has no Drive folder yet.")
                      }
                      folder = id
                  }
                  let meta = try await api.fileMetadata(folder)
                  guard meta["mimeType"]?.string == GoogleIds.folderType else { throw AppError("\(meta["name"]?.string ?? folder) is not a folder.") }
                  let files = try await api.listFolder(folder)
                  let rows: [JSONValue] = files.map {
                      ["name": $0["name"] ?? .null, "kind": .string(GoogleIds.kind($0["mimeType"]?.string)), "id": $0["id"] ?? .null,
                       "modified": $0["modifiedTime"] ?? .null, "url": $0["webViewLink"] ?? .null]
                  }
                  let name = meta["name"]?.string ?? folder
                  return ToolOutput(content: ["folder": .string(name), "folderId": .string(folder), "files": .array(rows)],
                                    summary: "Listed “\(name)” — \(files.count) item\(files.count == 1 ? "" : "s")",
                                    links: meta["webViewLink"]?.string.map { [ToolLink(title: name, url: $0)] } ?? [])
              })
    }

    var readTool: AssistantTool {
        .read("google_read_doc",
              "Returns the text of a Google Doc (by id or URL). Other file types cannot be read yet.",
              schema: ["type": "object",
                       "properties": ["file": ["type": "string", "description": "Document id or URL"]],
                       "required": ["file"], "additionalProperties": false],
              run: { [api] args in
                  guard let id = GoogleIds.fileId(from: args["file"]?.string) else { throw AppError("Not a Google Docs id or URL.") }
                  let meta = try await api.fileMetadata(id)
                  guard meta["mimeType"]?.string == GoogleIds.docType else {
                      throw AppError("\(meta["name"]?.string ?? id) is a \(GoogleIds.kind(meta["mimeType"]?.string)), not a Google Doc; only Google Docs can be read.")
                  }
                  let text = String(try await api.documentText(id).prefix(Self.maxDocumentCharacters))
                  let name = meta["name"]?.string ?? id
                  return ToolOutput(content: ["title": .string(name), "text": .string(text)],
                                    summary: "Read “\(name)”",
                                    links: meta["webViewLink"]?.string.map { [ToolLink(title: name, url: $0)] } ?? [])
              })
    }

    var createDocTool: AssistantTool {
        .write("google_create_doc",
               "Creates a Google Doc from Markdown (headings, paragraphs, lists, bold, italics, links) in the selected program's Drive folder or a subfolder of it. The user approves first.",
               schema: ["type": "object",
                        "properties": ["title": ["type": "string"],
                                       "markdown": ["type": "string", "description": "Content of the document"],
                                       "folder": ["type": "string", "description": "Folder id or URL inside the program folder (optional; default: the program folder)"]],
                        "required": ["title", "markdown"], "additionalProperties": false],
               scopedPlan: { [api] args, scope in
                   let title = (args["title"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                   guard !title.isEmpty, title.count <= 200 else { throw AppError("Give a title of at most 200 characters.") }
                   let markdown = args["markdown"]?.string ?? ""
                   guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppError("The document is empty.") }
                   let folder: String
                   if let f = args["folder"]?.string, !f.isEmpty {
                       guard let id = GoogleIds.fileId(from: f) else { throw AppError("Not a Drive folder id or URL: \(f)") }
                       folder = id
                   } else {
                       guard let id = GoogleIds.fileId(from: scope?.driveFolderId) else {
                           throw AppError("The selected program has no Drive folder yet.")
                       }
                       folder = id
                   }
                   let meta = try await api.fileMetadata(folder)
                   guard meta["mimeType"]?.string == GoogleIds.folderType else { throw AppError("\(meta["name"]?.string ?? folder) is not a folder.") }
                   let folderName = meta["name"]?.string ?? folder
                   let preview = markdown.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                       .filter { !$0.isEmpty }.prefix(5).joined(separator: " / ")
                   return ActionPlan(title: BillPersona.approvalTitle("create the document “\(title)” in “\(folderName)”"),
                                     rows: [ChangeRow(object: "Google Doc", record: title, field: "folder", new: folderName),
                                            ChangeRow(object: "Google Doc", record: title, field: "begins with", new: String(preview.prefix(300)))],
                                     targets: [.new(system: "google", object: "document", fields: ["parent": .string(folder)])],
                                     payload: ["title": .string(title), "markdown": .string(markdown), "parent": .string(folder)])
               },
               run: { [api] _, plan in
                   let title = plan.payload["title"]?.string ?? "", parent = plan.payload["parent"]?.string ?? ""
                   let id = try await api.createDocument(title: title, html: SimpleMarkdown.html(plan.payload["markdown"]?.string ?? ""),
                                                         parent: parent)
                   let url = "https://docs.google.com/document/d/\(id)/edit"
                   return ToolOutput(content: ["id": .string(id), "url": .string(url)], summary: "Created “\(title)”",
                                     links: [ToolLink(title: title, url: url)])
               })
    }

    /// Changes are allowed for the program's Drive folder and everything inside it (checked through the parents).
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        let root = GoogleIds.fileId(from: scope.driveFolderId)
        var reasons: [String] = []
        for t in targets {
            let id: String?
            switch t {
            case let .existing(_, _, fileId): id = fileId
            case let .new(_, _, fields): id = fields["parent"]?.string
            }
            guard let root else { reasons.append("\(t.label): the selected program has no Drive folder"); continue }
            guard let id, GoogleIds.isValid(id) else { reasons.append("\(t.label): no valid folder"); continue }
            if try await !isInside(id, root: root) {
                reasons.append("\(t.label): not in the selected program's Drive folder")
            }
        }
        return reasons
    }

    /// Whether `id` is `root` or below it. Fails closed after `maxDepth` levels.
    func isInside(_ id: String, root: String) async throws -> Bool {
        var frontier = [id], seen = Set<String>()
        for _ in 0..<Self.maxDepth {
            if frontier.contains(root) { return true }
            var next: [String] = []
            for f in frontier where seen.insert(f).inserted {
                next += (try await api.fileMetadata(f))["parents"]?.array?.compactMap(\.string) ?? []
            }
            guard !next.isEmpty else { return false }
            frontier = next
        }
        return false
    }
}

// MARK: - Gmail

public struct GmailIntegration: AssistantIntegration {
    public let id = "gmail"
    public let displayName = "Gmail"
    let api: any GoogleAPI
    let connected: @Sendable () -> Bool
    static let maxRecipients = 20
    static let maxBodyCharacters = 50_000

    public init(api: any GoogleAPI, isConnected: @escaping @Sendable () -> Bool) {
        self.api = api; self.connected = isConnected
    }

    public var isConnected: Bool { connected() }

    public var systemNotes: String {
        """
        Gmail: the team's mailbox the app is signed in to. gmail_search takes Gmail search syntax (from:, to:, \
        subject:, after:2026/01/31, has:attachment, in:sent …) and returns headers and snippets; gmail_read returns \
        one message. gmail_send sends plain-text mail from this mailbox with the user's signature, also as a reply \
        in an existing thread. Every email is shown to the user in full and sent only after approval; it cannot be \
        recalled. Write emails in the language and tone the recipient expects; Bill's formal voice suits them.
        """
    }

    public var tools: [AssistantTool] { [searchTool, readTool, sendTool] }

    static func row(_ m: MailMessage) -> JSONValue {
        ["id": .string(m.id), "threadId": .string(m.threadId), "from": .string(m.from), "to": .string(m.to),
         "cc": .string(m.cc), "subject": .string(m.subject), "date": .string(ISO8601DateFormatter().string(from: m.date)),
         "snippet": .string(m.snippet)]
    }

    static func link(_ m: MailMessage) -> ToolLink {
        ToolLink(title: m.subject, url: "https://mail.google.com/mail/u/0/#all/\(m.threadId.isEmpty ? m.id : m.threadId)")
    }

    var searchTool: AssistantTool {
        .read("gmail_search",
              "Searches the mailbox with Gmail search syntax; returns sender, recipients, subject, date and a snippet of each message, newest first.",
              schema: ["type": "object",
                       "properties": ["query": ["type": "string"],
                                      "max": ["type": "integer", "description": "At most this many messages (default 20, up to 100)"]],
                       "required": ["query"], "additionalProperties": false],
              run: { [api] args in
                  let q = (args["query"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                  guard !q.isEmpty else { throw AppError("Give a search query.") }
                  let max = Swift.min(Swift.max(args["max"]?.int ?? 20, 1), 100)
                  let found = try await api.searchMail(query: q, max: max)
                  return ToolOutput(content: ["messages": .array(found.map(Self.row))],
                                    summary: "Searched mail “\(q)” — \(found.count) message\(found.count == 1 ? "" : "s")",
                                    links: found.prefix(5).map(Self.link))
              })
    }

    var readTool: AssistantTool {
        .read("gmail_read",
              "Returns one email with its full text (by message id from gmail_search).",
              schema: ["type": "object", "properties": ["id": ["type": "string"]], "required": ["id"], "additionalProperties": false],
              run: { [api] args in
                  let id = args["id"]?.string ?? ""
                  guard GoogleIds.isValidMessageId(id) else { throw AppError("Not a Gmail message id.") }
                  let m = try await api.mailMessage(id)
                  var row = Self.row(m).object ?? [:]
                  row["body"] = .string(String(m.body.prefix(Self.maxBodyCharacters)))
                  return ToolOutput(content: .object(row), summary: "Read mail “\(m.subject)”", links: [Self.link(m)])
              })
    }

    var sendTool: AssistantTool {
        .write("gmail_send",
               "Sends a plain-text email from the team's mailbox (the user's signature is added). Set replyTo to a message id to answer in its thread. The user sees the whole email and approves first; sent mail cannot be recalled.",
               schema: ["type": "object",
                        "properties": ["to": ["type": "array", "items": ["type": "string"]],
                                       "cc": ["type": "array", "items": ["type": "string"]],
                                       "subject": ["type": "string", "description": "Optional for replies (default: Re: …)"],
                                       "body": ["type": "string"],
                                       "replyTo": ["type": "string", "description": "Message id to reply to (optional)"]],
                        "required": ["to", "body"], "additionalProperties": false],
               plan: { [api] args in
                   func list(_ k: String) -> [String] {
                       (args[k]?.array ?? []).compactMap(\.string).map { EmailRules.address(from: $0).trimmingCharacters(in: .whitespaces) }
                           .filter { !$0.isEmpty }
                   }
                   let to = list("to"), cc = list("cc")
                   guard !to.isEmpty else { throw AppError("Give at least one recipient.") }
                   let bad = (to + cc).filter { !GoogleIds.isEmail($0) }
                   guard bad.isEmpty else { throw AppError("Not valid email addresses: \(bad.joined(separator: ", ")).") }
                   guard to.count + cc.count <= Self.maxRecipients else { throw AppError("At most \(Self.maxRecipients) recipients per email.") }
                   let body = args["body"]?.string ?? ""
                   guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppError("The email is empty.") }
                   guard body.count <= Self.maxBodyCharacters else { throw AppError("The email is too long.") }

                   var mail = OutgoingMail(to: to, cc: cc, subject: "", body: body)
                   var subject = (args["subject"]?.string ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
                       .trimmingCharacters(in: .whitespaces)
                   var rows: [ChangeRow] = []
                   if let r = args["replyTo"]?.string, !r.isEmpty {
                       guard GoogleIds.isValidMessageId(r) else { throw AppError("Not a Gmail message id: \(r)") }
                       let orig = try await api.mailMessage(r)
                       mail.threadId = orig.threadId
                       mail.inReplyTo = orig.rfcMessageId.isEmpty ? nil : orig.rfcMessageId
                       mail.references = ([orig.references, orig.rfcMessageId].filter { !$0.isEmpty }).joined(separator: " ")
                       if subject.isEmpty { subject = orig.subject.lowercased().hasPrefix("re:") ? orig.subject : "Re: \(orig.subject)" }
                       rows.append(ChangeRow(object: "Email", record: subject, field: "in reply to", new: "\(orig.from): \(orig.subject)"))
                   }
                   guard !subject.isEmpty else { throw AppError("Give a subject.") }
                   mail.subject = String(subject.prefix(250))
                   rows = [ChangeRow(object: "Email", record: mail.subject, field: "to", new: to.joined(separator: ", "))]
                       + (cc.isEmpty ? [] : [ChangeRow(object: "Email", record: mail.subject, field: "cc", new: cc.joined(separator: ", "))])
                       + [ChangeRow(object: "Email", record: mail.subject, field: "subject", new: mail.subject)]
                       + rows
                       + [ChangeRow(object: "Email", record: mail.subject, field: "text", new: body)]
                   let n = to.count + cc.count
                   return ActionPlan(title: BillPersona.approvalTitle("send this email to \(n == 1 ? to[0] : "\(n) recipients")"),
                                     rows: rows,
                                     warnings: ["It is sent from the team's Gmail account with your signature and cannot be recalled."],
                                     targets: [.new(system: "gmail", object: "email",
                                                    fields: ["to": .array((to + cc).map { .string($0) })])],
                                     payload: ["to": .array(to.map { .string($0) }), "cc": .array(cc.map { .string($0) }),
                                               "subject": .string(mail.subject), "body": .string(body),
                                               "threadId": mail.threadId.map(JSONValue.string) ?? .null,
                                               "inReplyTo": mail.inReplyTo.map(JSONValue.string) ?? .null,
                                               "references": mail.references.map(JSONValue.string) ?? .null])
               },
               run: { [api] _, plan in
                   let p = plan.payload
                   func strings(_ k: String) -> [String] { (p[k]?.array ?? []).compactMap(\.string) }
                   let mail = OutgoingMail(to: strings("to"), cc: strings("cc"), subject: p["subject"]?.string ?? "",
                                           body: p["body"]?.string ?? "", threadId: p["threadId"]?.string,
                                           inReplyTo: p["inReplyTo"]?.string, references: p["references"]?.string)
                   let id = try await api.sendMail(mail)
                   return ToolOutput(content: ["sent": true, "id": .string(id)],
                                     summary: "Sent “\(mail.subject)” to \((mail.to + mail.cc).joined(separator: ", "))",
                                     links: [ToolLink(title: mail.subject, url: "https://mail.google.com/mail/u/0/#all/\(mail.threadId ?? id)")])
               })
    }

    /// Emails are not records of a program; with a program selected and changes allowed, the approval card
    /// (which shows the whole email) is the check.
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        targets.compactMap { t in
            if case let .new(system, object, _) = t, system == "gmail", object == "email" { return nil }
            return "\(t.label): Bill can only send emails"
        }
    }
}
