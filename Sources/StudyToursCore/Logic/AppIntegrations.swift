import Foundation

// Bill's tools for what the app itself already connects to: the tour calendar, the team chat, and the tour data the
// app keeps (agenda, feedback). They reuse the app's Google connection; the app supplies the current tour's details.

// MARK: - Google Calendar

/// The tour calendar the app syncs the agenda to. Read-only: changes go through the agenda (`tour_agenda_save`),
/// which the app then pushes to the calendars, so calendar and agenda never drift apart.
public struct GoogleCalendarIntegration: AssistantIntegration {
    public let id = "calendar"
    public let displayName = "Google Calendar"
    let api: any GoogleAPI
    let connected: @Sendable () -> Bool
    /// The selected tour's calendar and dates, or nil without a selected program.
    let tour: @Sendable () async -> (calendarId: String, start: Date, end: Date)?

    public init(api: any GoogleAPI, isConnected: @escaping @Sendable () -> Bool,
                tour: @escaping @Sendable () async -> (calendarId: String, start: Date, end: Date)?) {
        self.api = api; self.connected = isConnected; self.tour = tour
    }

    public var isConnected: Bool { connected() }

    public var systemNotes: String {
        """
        Google Calendar: the calendar the app syncs the selected tour's agenda to. calendar_events lists its events \
        (default: the tour days). Read-only — to add or change an entry, use tour_agenda_save; the app then updates \
        the calendars.
        """
    }

    public var tools: [AssistantTool] { [eventsTool] }

    var eventsTool: AssistantTool {
        .read("calendar_events",
              "Lists the events of the selected tour's calendar between two dates (YYYY-MM-DD, default: the tour's first to last day): title, start, end, location, description and link.",
              schema: ["type": "object",
                       "properties": ["from": ["type": "string", "description": "First day, YYYY-MM-DD"],
                                      "to": ["type": "string", "description": "Last day, YYYY-MM-DD"]],
                       "additionalProperties": false],
              run: { [api, tour] args in
                  guard let t = await tour() else { throw AppError("No program is selected. Ask the user to select the tour's program first.") }
                  let cal = Calendar.current
                  let from = args["from"]?.string.flatMap(TourIntegration.day) ?? cal.startOfDay(for: t.start)
                  let lastDay = args["to"]?.string.flatMap(TourIntegration.day) ?? cal.startOfDay(for: t.end)
                  let to = cal.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay
                  guard to > from else { throw AppError("The end date is before the start date.") }
                  let items = try await api.calendarEvents(calendarId: t.calendarId, from: from, to: to)
                  let events: [JSONValue] = items.map { e in
                      var o: [String: JSONValue] = ["title": e["summary"] ?? "(no title)",
                                                    "start": e["start"]?["dateTime"] ?? e["start"]?["date"] ?? .null,
                                                    "end": e["end"]?["dateTime"] ?? e["end"]?["date"] ?? .null]
                      if let l = e["location"]?.string, !l.isEmpty { o["location"] = .string(l) }
                      if let d = e["description"]?.string, !d.isEmpty { o["description"] = .string(String(d.prefix(1_000))) }
                      if let u = e["htmlLink"]?.string { o["link"] = .string(u) }
                      if e["status"]?.string == "tentative" { o["tentative"] = true }
                      return .object(o)
                  }
                  return ToolOutput(content: ["events": .array(events)], summary: "Calendar — \(events.count) events")
              })
    }
}

// MARK: - Team chat (Google Chat)

/// The team's Google Chat space chosen in Settings. Reading is open; posting is a change the user approves.
public struct TeamChatIntegration: AssistantIntegration {
    public let id = "chat"
    public let displayName = "Team chat"
    let api: any GoogleAPI
    let connected: @Sendable () -> Bool
    /// "spaces/…" of the team space, or nil if none is set up.
    let space: @Sendable () async -> String?
    static let maxText = 4_000

    public init(api: any GoogleAPI, isConnected: @escaping @Sendable () -> Bool, space: @escaping @Sendable () async -> String?) {
        self.api = api; self.connected = isConnected; self.space = space
    }

    public var isConnected: Bool { connected() }

    public var systemNotes: String {
        """
        Team chat: the organizing team's Google Chat space (chosen in the app's Settings). chat_read returns the \
        newest messages; chat_post posts a message as the signed-in user after the user approves it — the whole \
        team sees it. Keep posts short and in the team's usual tone.
        """
    }

    public var tools: [AssistantTool] { [readTool, postTool] }

    var readTool: AssistantTool {
        .read("chat_read",
              "Returns the newest messages of the team's chat space (sender, time, text), oldest first.",
              schema: ["type": "object",
                       "properties": ["max": ["type": "integer", "description": "1–100, default 30"]],
                       "additionalProperties": false],
              run: { [api, space] args in
                  guard let s = await space() else { throw AppError("No team chat space is set up (Settings → Team chat).") }
                  let max = Swift.min(Swift.max(args["max"]?.int ?? 30, 1), 100)
                  let f = ISO8601DateFormatter()
                  let messages: [JSONValue] = try await api.teamChatMessages(space: s, max: max).map {
                      ["from": .string($0.senderName.isEmpty ? $0.senderId : $0.senderName), "time": .string(f.string(from: $0.created)),
                       "text": .string($0.text)]
                  }
                  return ToolOutput(content: ["messages": .array(messages)], summary: "Team chat — \(messages.count) messages")
              })
    }

    var postTool: AssistantTool {
        .write("chat_post",
               "Posts a message to the team's chat space as the signed-in user. The user sees the message and approves first; the whole team sees it.",
               schema: ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"], "additionalProperties": false],
               plan: { [space] args in
                   let text = (args["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                   guard !text.isEmpty else { throw AppError("The message is empty.") }
                   guard text.count <= Self.maxText else { throw AppError("At most \(Self.maxText) characters per message.") }
                   guard let s = await space() else { throw AppError("No team chat space is set up (Settings → Team chat).") }
                   return ActionPlan(title: BillPersona.approvalTitle("post this message to the team chat"),
                                     rows: [ChangeRow(object: "Team chat", record: "message", new: text)],
                                     targets: [.new(system: "chat", object: "message", fields: ["space": .string(s)])],
                                     payload: ["space": .string(s), "text": .string(text)])
               },
               run: { [api] _, plan in
                   try await api.postTeamChat(space: plan.payload["space"]?.string ?? "", text: plan.payload["text"]?.string ?? "")
                   return ToolOutput(content: ["status": "posted"], summary: "Posted to the team chat")
               })
    }

    /// The team space is shared by all programs; a post is allowed while a program is selected (the engine checks
    /// that), but only to the configured space.
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        let configured = await space()
        return targets.compactMap { t in
            if case let .new(_, _, fields) = t, let s = fields["space"]?.string, s == configured { return nil }
            return "\(t.label): not the team's chat space"
        }
    }
}

// MARK: - Tour data in the app (agenda, feedback)

/// What the app supplies about the selected tour.
public struct TourAccess: Sendable {
    /// Program id and agenda of the selected tour, or nil without a selected program.
    public var agenda: @Sendable () async -> (programId: String, items: [AgendaItem])?
    /// Adds or replaces an agenda entry of the selected tour (the app then syncs the calendars).
    public var saveAgenda: @Sendable (AgendaItem) async throws -> Void
    /// The feedback form's summary (reloaded), or nil if the tour has no feedback form.
    public var feedback: @Sendable () async throws -> Feedback.Summary?

    public init(agenda: @escaping @Sendable () async -> (programId: String, items: [AgendaItem])?,
                saveAgenda: @escaping @Sendable (AgendaItem) async throws -> Void,
                feedback: @escaping @Sendable () async throws -> Feedback.Summary?) {
        self.agenda = agenda; self.saveAgenda = saveAgenda; self.feedback = feedback
    }
}

/// The selected tour's agenda and feedback as the app keeps them.
public struct TourIntegration: AssistantIntegration {
    public let id = "tour"
    public let displayName = "Tour (app)"
    let access: TourAccess

    public init(access: TourAccess) { self.access = access }

    public var isConnected: Bool { true }

    public var systemNotes: String {
        """
        Tour (app): the selected tour as the app keeps it. tour_agenda lists the agenda (also entries not yet synced \
        to the calendars); tour_agenda_save adds an entry or changes one that does not come from a host visit — host \
        visit entries follow their Opportunity in Salesforce, change those there. Saved entries are synced to Google \
        Calendar and Salesforce by the app. tour_feedback returns the feedback form's results: ratings, choices, the \
        quotes participants agreed to publish (with their names) and all other free-text answers anonymously. Never \
        try to find out who wrote an anonymous answer, and never quote anonymous answers outside the organizing team.
        """
    }

    public var tools: [AssistantTool] { [agendaTool, saveTool, feedbackTool] }

    static func day(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: s)
    }

    /// "2026-09-30T14:00" (local time of this Mac, like the app's agenda).
    static func time(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    static func timeString(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return f.string(from: d)
    }

    static func row(_ i: AgendaItem) -> JSONValue {
        var o: [String: JSONValue] = ["id": .string(i.id.uuidString), "title": .string(i.title), "kind": .string(i.kind.rawValue),
                                      "start": .string(timeString(i.start)), "end": .string(timeString(i.end)),
                                      "public": .bool(i.publicItem)]
        if !i.location.isEmpty { o["location"] = .string(i.location) }
        if !i.details.isEmpty { o["details"] = .string(i.details) }
        if i.opportunityId != nil { o["fromHostVisit"] = true }
        if i.tentative == true { o["tentative"] = true }
        if i.needsSync { o["notSyncedYet"] = true }
        return .object(o)
    }

    var agendaTool: AssistantTool {
        .read("tour_agenda",
              "Lists the selected tour's agenda as the app keeps it (times in local time, YYYY-MM-DDTHH:MM): id, title, kind, start, end, location, details, whether it is public, comes from a host visit, is tentative or not yet synced.",
              schema: ["type": "object", "properties": [:], "additionalProperties": false],
              run: { [access] _ in
                  guard let a = await access.agenda() else { throw AppError("No program is selected. Ask the user to select the tour's program first.") }
                  let items = a.items.sorted { $0.start < $1.start }
                  return ToolOutput(content: ["agenda": .array(items.map(Self.row))], summary: "Agenda — \(items.count) entries")
              })
    }

    var saveTool: AssistantTool {
        let kinds = AgendaKind.allCases.filter { $0 != .visit }.map(\.rawValue)
        return .write("tour_agenda_save",
               "Adds an agenda entry to the selected tour, or changes one (give its id). Not for host visit entries — those follow Salesforce. Times are local time, YYYY-MM-DDTHH:MM. The user approves first; the app then syncs the calendars.",
               schema: ["type": "object",
                        "properties": ["id": ["type": "string", "description": "Entry id from tour_agenda, to change an entry (omit to add one)"],
                                       "title": ["type": "string"],
                                       "kind": ["type": "string", "enum": .array(kinds.map { .string($0) })],
                                       "start": ["type": "string", "description": "YYYY-MM-DDTHH:MM"],
                                       "end": ["type": "string", "description": "YYYY-MM-DDTHH:MM"],
                                       "location": ["type": "string"], "details": ["type": "string"],
                                       "public": ["type": "boolean", "description": "Shown in the participants' agenda (default true)"]],
                        "additionalProperties": false],
               plan: { [access] args in
                   guard let a = await access.agenda() else { throw AppError("No program is selected.") }
                   var item: AgendaItem
                   var old: AgendaItem?
                   if let id = args["id"]?.string {
                       guard let found = a.items.first(where: { $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame }) else {
                           throw AppError("No agenda entry with id \(id) in the selected tour.")
                       }
                       guard found.opportunityId == nil else {
                           throw AppError("“\(found.title)” comes from a host visit; change the visit (Opportunity) in Salesforce instead.")
                       }
                       item = found; old = found
                   } else {
                       guard let title = args["title"]?.string, let s = Self.time(args["start"]?.string) else {
                           throw AppError("A new entry needs a title and a start (YYYY-MM-DDTHH:MM).")
                       }
                       item = AgendaItem(title: title, kind: .other, start: s, end: s.addingTimeInterval(3_600))
                   }
                   if let t = args["title"]?.string {
                       let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
                       guard !t.isEmpty, t.count <= 200 else { throw AppError("Give a title of at most 200 characters.") }
                       item.title = t
                   }
                   if let k = args["kind"]?.string {
                       guard let kind = AgendaKind(rawValue: k), kind != .visit else { throw AppError("Unknown kind \(k).") }
                       item.kind = kind
                   }
                   if let s = args["start"]?.string {
                       guard let d = Self.time(s) else { throw AppError("Start must be YYYY-MM-DDTHH:MM.") }
                       let length = item.end.timeIntervalSince(item.start)
                       item.start = d
                       if args["end"] == nil { item.end = d.addingTimeInterval(max(length, 900)) }
                   }
                   if let e = args["end"]?.string {
                       guard let d = Self.time(e) else { throw AppError("End must be YYYY-MM-DDTHH:MM.") }
                       item.end = d
                   }
                   guard item.end > item.start else { throw AppError("The entry must end after it starts.") }
                   if let l = args["location"]?.string { item.location = l }
                   if let d = args["details"]?.string { item.details = d }
                   if let p = args["public"]?.bool { item.publicItem = p }

                   func show(_ i: AgendaItem?) -> [String: String] {
                       guard let i else { return [:] }
                       return ["title": i.title, "kind": i.kind.rawValue, "start": Self.timeString(i.start), "end": Self.timeString(i.end),
                               "location": i.location, "details": i.details, "public": i.publicItem ? "yes" : "no"]
                   }
                   let before = show(old), after = show(item)
                   let rows = ["title", "kind", "start", "end", "location", "details", "public"].compactMap { f -> ChangeRow? in
                       guard before[f] != after[f], !(old == nil && (after[f] ?? "").isEmpty) else { return nil }
                       return ChangeRow(object: "Agenda", record: item.title, field: f, old: before[f], new: after[f])
                   }
                   guard !rows.isEmpty else { throw AppError("Nothing would change.") }
                   let data = try JSONEncoder().encode(item)
                   return ActionPlan(title: BillPersona.approvalTitle(old == nil ? "add “\(item.title)” to the agenda" : "change the agenda entry “\(old!.title)”"),
                                     rows: rows,
                                     targets: [old == nil ? .new(system: "tour", object: "agenda entry", fields: ["programId": .string(a.programId)])
                                               : .existing(system: "tour", object: "agenda entry", id: item.id.uuidString)],
                                     payload: ["programId": .string(a.programId), "item": .string(data.base64EncodedString())])
               },
               run: { [access] _, plan in
                   guard let b64 = plan.payload["item"]?.string, let data = Data(base64Encoded: b64),
                         let item = try? JSONDecoder().decode(AgendaItem.self, from: data) else { throw AppError("The approved change is incomplete.") }
                   guard let a = await access.agenda(), a.programId == plan.payload["programId"]?.string else {
                       throw AppError("Another program was selected in the meantime; nothing was changed.")
                   }
                   try await access.saveAgenda(item)
                   return ToolOutput(content: ["status": "saved", "entry": Self.row(item)],
                                     summary: "Saved “\(item.title)” on the agenda (calendars follow)")
               })
    }

    var feedbackTool: AssistantTool {
        .read("tour_feedback",
              "Returns the selected tour's feedback form results: number of responses, ratings (averages), choice counts, the quotes participants agreed to publish (with their names) and all other free-text answers anonymously, by question.",
              schema: ["type": "object", "properties": [:], "additionalProperties": false],
              run: { [access] _ in
                  guard let s = try await access.feedback() else { throw AppError("The selected tour has no feedback form yet.") }
                  let ratings: [JSONValue] = s.ratings.map {
                      ["question": .string($0.question), "average": .number((($0.average * 10).rounded()) / 10),
                       "scale": .string("\($0.low)–\($0.high)"), "answers": .number(Double($0.count))]
                  }
                  let choices: [JSONValue] = s.choices.map { c in
                      ["question": .string(c.question), "answers": .number(Double(c.total)),
                       "counts": .object(Dictionary(c.counts.map { ($0.option, JSONValue.number(Double($0.count))) }, uniquingKeysWith: { a, _ in a }))]
                  }
                  let quotes: [JSONValue] = s.quotes.map {
                      ["text": .string($0.text), "by": .string($0.attribution ?? "anonymous"), "question": .string($0.question)]
                  }
                  let answers: [JSONValue] = s.answers.map { ["question": .string($0.question), "text": .string($0.text)] }
                  return ToolOutput(content: ["responses": .number(Double(s.responseCount)), "ratings": .array(ratings),
                                              "choices": .array(choices), "publishableQuotes": .array(quotes),
                                              "anonymousAnswers": .array(answers)],
                                    summary: "Feedback — \(s.responseCount) responses")
              })
    }

    /// Agenda changes are allowed only for the selected program's agenda.
    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        guard let a = await access.agenda(), a.programId == scope.programId else {
            return targets.map { "\($0.label): the app's selected tour is not the selected program" }
        }
        return targets.compactMap { t in
            switch t {
            case let .new(_, _, fields): return fields["programId"]?.string == scope.programId ? nil : "\(t.label): another program"
            case let .existing(_, _, id): return a.items.contains { $0.id.uuidString == id } ? nil : "\(t.label): not on this tour's agenda"
            }
        }
    }
}
