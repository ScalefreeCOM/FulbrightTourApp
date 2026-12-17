import Foundation

// Bill's Salesforce tools: open read access (describe, any SOQL) and approved changes (create, update, convert, and removing
// relationships — program members and contact roles) limited to the selected program. Records themselves are never deleted. Passport and emergency-contact data is blocked in every direction.

// MARK: - API surface

/// The Salesforce calls the integration needs. `SalesforceClient` implements it; tests use a fake.
public protocol SalesforceAPI: Sendable {
    var instanceURL: String { get }
    /// One page of a SOQL query: `{totalSize, done, records}`.
    func queryPage(_ soql: String) async throws -> JSONValue
    /// All records of a SOQL query (every page).
    func queryAll(_ soql: String) async throws -> [JSONValue]
    /// `/sobjects/{name}/describe`.
    func describeObject(_ name: String) async throws -> JSONValue
    /// `/sobjects` (all objects).
    func describeGlobal() async throws -> JSONValue
    /// Composite create/update (`allOrNone: false`): one result `{id, success, errors}` per record.
    func compositeCreate(_ records: [JSONValue]) async throws -> [JSONValue]
    func compositeUpdate(_ records: [JSONValue]) async throws -> [JSONValue]
    func compositeDelete(_ ids: [String]) async throws -> [JSONValue]
    /// Salesforce's own lead conversion (SOAP `convertLead`), without an opportunity. `accountId` nil: Salesforce
    /// creates an account from the lead's company. `contactId`: merge into that existing contact.
    func convertLead(_ leadId: String, accountId: String?, contactId: String?) async throws -> SalesforceSOAP.ConvertResult
}

extension SalesforceAPI {
    public func convertLead(_ leadId: String, accountId: String?, contactId: String?) async throws -> SalesforceSOAP.ConvertResult {
        throw AppError("Lead conversion is not available.")
    }
    public func queryAll(_ soql: String) async throws -> [JSONValue] { try await queryPage(soql)["records"]?.array ?? [] }
}

extension SalesforceClient: SalesforceAPI {
    public func queryAll(_ soql: String) async throws -> [JSONValue] {
        try await query(soql).map { JSONValue(any: $0) }
    }
    public func queryPage(_ soql: String) async throws -> JSONValue {
        var c = URLComponents()
        c.queryItems = [.init(name: "q", value: soql)]
        return JSONValue(any: try await call("GET", "/query?" + (c.percentEncodedQuery ?? "")))
    }
    public func describeObject(_ name: String) async throws -> JSONValue {
        JSONValue(any: try await call("GET", "/sobjects/\(name)/describe"))
    }
    public func describeGlobal() async throws -> JSONValue { JSONValue(any: try await call("GET", "/sobjects")) }
    public func compositeCreate(_ records: [JSONValue]) async throws -> [JSONValue] {
        JSONValue(any: try await call("POST", "/composite/sobjects", body: ["allOrNone": false, "records": records.map(\.any)])).array ?? []
    }
    public func compositeUpdate(_ records: [JSONValue]) async throws -> [JSONValue] {
        JSONValue(any: try await call("PATCH", "/composite/sobjects", body: ["allOrNone": false, "records": records.map(\.any)])).array ?? []
    }
    public func compositeDelete(_ ids: [String]) async throws -> [JSONValue] {
        JSONValue(any: try await call("DELETE", "/composite/sobjects?allOrNone=false&ids=\(ids.joined(separator: ","))")).array ?? []
    }
}

// MARK: - Guard for personal data

/// Passport/identity-document and emergency-contact fields (the data deleted after the tour) never reach Claude
/// and can't be written by Bill.
public enum SalesforceGuard {

    /// Lowercased API names of the blocked fields, from the org's field mapping.
    public static var blockedFields: Set<String> {
        Set(ParticipantField.allCases.filter(\.isDeletableAfterTour).map { $0.defaultSalesforceField.lowercased() }
            .filter { !$0.isEmpty })
    }

    /// Why a SOQL query may not run, or nil. Any mention of a blocked field (also through relationships like
    /// `Lead.Identification_Number__c`, in filters or aggregates) and `FIELDS(ALL)` / `FIELDS(CUSTOM)` are refused.
    public static func refusal(soql: String) -> String? {
        let lower = soql.lowercased()
        if lower.range(of: #"fields\s*\(\s*(all|custom)\s*\)"#, options: .regularExpression) != nil {
            return "FIELDS(ALL) and FIELDS(CUSTOM) are not allowed, because they would include passport data. Name the fields you need."
        }
        let blocked = blockedFields
        let tokens = Set(lower.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init))
        let hits = tokens.intersection(blocked).sorted()
        guard hits.isEmpty else {
            return "The query mentions passport or emergency-contact fields (\(hits.joined(separator: ", "))), which Bill may not access."
        }
        return nil
    }

    /// Blocked field names among `fields` (case-insensitive), in the caller's spelling.
    public static func blocked(in fields: some Sequence<String>) -> [String] {
        let b = blockedFields
        return fields.filter { b.contains($0.lowercased()) }.sorted()
    }

    /// Removes blocked fields from a result, at any depth.
    public static func strip(_ v: JSONValue) -> JSONValue {
        let b = blockedFields
        func go(_ v: JSONValue) -> JSONValue {
            switch v {
            case .object(let o):
                return .object(o.filter { !b.contains($0.key.lowercased()) }.mapValues(go))
            case .array(let a): return .array(a.map(go))
            default: return v
            }
        }
        return go(v)
    }
}

// MARK: - Helpers

enum SFIds {
    /// Salesforce ids: 15 or 18 letters/digits. Everything put into SOQL is checked against this.
    static func isValid(_ s: String) -> Bool {
        (s.count == 15 || s.count == 18) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
    static func isValidName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 80 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
    /// 15- and 18-character forms of the same id compare equal.
    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b, a.count >= 15, b.count >= 15 else { return false }
        return a.prefix(15) == b.prefix(15)
    }
    static func list(_ ids: [String]) -> String { ids.map { "'\($0)'" }.joined(separator: ",") }

    /// Object type from the id's key prefix (standard objects only).
    static func objectType(of id: String) -> String? {
        switch id.prefix(3) {
        case "701": return "Campaign"
        case "006": return "Opportunity"
        case "00Q": return "Lead"
        case "003": return "Contact"
        case "001": return "Account"
        case "00T": return "Task"
        case "00U": return "Event"
        case "00v": return "CampaignMember"
        case "00K": return "OpportunityContactRole"
        case "005": return "User"
        default: return nil
        }
    }

    static func display(_ v: JSONValue?) -> String? {
        guard let v else { return nil }
        switch v {
        case .null: return nil
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        default: return v.jsonString
        }
    }
}

/// Describe results, fetched once per object per conversation.
actor SalesforceDescribeCache {
    private var cache: [String: JSONValue] = [:]
    func describe(_ object: String, api: any SalesforceAPI) async throws -> JSONValue {
        if let c = cache[object.lowercased()] { return c }
        let d = try await api.describeObject(object)
        cache[object.lowercased()] = d
        return d
    }
}

// MARK: - Integration

public struct SalesforceIntegration: AssistantIntegration {
    public let id = "salesforce"
    public let displayName = "Salesforce"
    let api: any SalesforceAPI
    let connected: @Sendable () -> Bool
    let describes = SalesforceDescribeCache()

    /// Most records per change (one approval).
    static let maxRecordsPerChange = 200
    /// Rows returned to Claude per query when the query has no LIMIT.
    static let defaultLimit = 200

    public init(api: any SalesforceAPI, isConnected: @escaping @Sendable () -> Bool) {
        self.api = api
        self.connected = isConnected
    }

    public var isConnected: Bool { connected() }

    public var systemNotes: String {
        """
        The team's database is Salesforce. Never show record ids (e.g. 701…, 006…, 003…, 00Q…) to the user: name \
        records by their name (people by first and last name) and use the record links the tools return. Ids are \
        for your tool calls only.
        Their vocabulary:
        - program (study tour) = Campaign. Child campaigns (ParentId = the program) hold follow-ups such as thank-you letters.
        - host visit = Opportunity with CampaignId = the program and AccountId = the host organisation. Stages: \
        \(SFMap["hostVisit.stageIdentified"]) (identified), \(SFMap["hostVisit.stageLetterSent"]) (letter sent), \
        \(SFMap.list("hostVisit.stagesInDiscussion").joined(separator: " / ")) (in discussion), \
        \(SFMap["hostVisit.stageConfirmed"]) (confirmed), \(SFMap["hostVisit.stageDeclined"]) (declined). \
        Visit times: \(SFMap["hostVisit.visitStart"]), \(SFMap["hostVisit.visitEnd"]); participant list deadline: \
        \(SFMap["hostVisit.listDeadline"]); meeting address: \(SFMap["hostVisit.location"]).
        - host organisation = Account; official or assistant at a host = Contact, linked to a visit through \
        OpportunityContactRole. \(SFMap["contact.vip"]) marks officials.
        - member (participant) = Lead, part of a program through CampaignMember; attendance in \
        \(SFMap["programMember.attendanceStatus"]) ("\(SFMap["programMember.attendingValue"])" = takes part).
        - checklist item = Task with \(SFMap["task.phase"]) and WhatId = the program.
        - Tasks whose subject starts with "\(BillAudit.subjectPrefix)" are the audit trail of your chats: the app \
        records every prompt and answer on the program. They are not checklist items or to-dos; leave them out of \
        answers unless the user asks about the chat history. You cannot change or delete them.
        - program fields: city \(SFMap["program.city"]), Drive folder \(SFMap["program.driveFolder"]), agenda \
        \(SFMap["program.agendaDocument"]).

        Working with Salesforce:
        - Use salesforce_describe before using fields you are not sure of; do not guess field names.
        - Queries without LIMIT return at most \(Self.defaultLimit) rows; use COUNT() or filters for overviews.
        - Passport, identity-document and emergency-contact fields are blocked; queries naming them are refused.
        - Before creating records, fill every field salesforce_describe marks as required. If its format is not \
        obvious (e.g. a greeting or salutation field), query a few existing records and follow their style, in the \
        person's language and with their title (e.g. "Dear Dr. Doe:", "Sehr geehrte Frau Dr. Doe,").
        - To turn a Lead into a Contact, use salesforce_convert_lead (Salesforce's own conversion), not \
        salesforce_create. Any Lead can be converted, also one outside the selected program. Search for an existing \
        Contact (to merge into) and the Account first; give a missing greeting in leadFields.
        - If a create fails with DUPLICATES_DETECTED, the person or organisation probably exists already (a person \
        also as a Lead or Contact): search for it and use the existing record instead of retrying.
        - You cannot delete records (Leads, Contacts, Accounts, programs, host visits, tasks …). You can only remove \
        relationships of the selected program with salesforce_remove_relationship: a member from the program \
        (CampaignMember) or a contact from one of its host visits (OpportunityContactRole). Query their ids first. If a \
        record itself should be deleted, say so and ask the user to delete it in Salesforce.
        - Every create and update is shown to the user for approval and must belong to the selected \
        program: the program and its child campaigns, its host visits and their contact roles, contacts and \
        members linked to it, and tasks on these. Existing Accounts and all other objects are read-only.
        - Exception: new Leads (members) and Contacts (officials) may be created regardless of the program. Look \
        them up first (name and email) so you do not create duplicates. To make a new person part of the selected \
        program, also create a CampaignMember (CampaignId = the program) or, for a host official, an \
        OpportunityContactRole on one of its host visits. Changing existing people still needs them to belong to \
        the program.
        - New Accounts (host organisations) may also be created regardless of the program. Search first by parts of \
        the name, also in other languages and by abbreviation, and use the existing Account if there is one. Fill the \
        billing address only with what the user gave or a source confirms. You cannot change an Account afterwards, \
        so get it right before creating it. To make the organisation a host of the selected program, also create an \
        Opportunity with its AccountId and CampaignId = the program; create the Account first, because the \
        Opportunity needs its id.
        """
    }

    public var tools: [AssistantTool] {
        ([describeTool, queryTool] + [createTool, updateTool, convertLeadTool, removeRelationshipTool, copyHostVisitsTool].map(showingNames))
            .map(namingLinks).map(namingTexts)
    }

    /// Tool lines, errors and warnings show names instead of record ids (the model still gets the ids).
    func namingTexts(_ tool: AssistantTool) -> AssistantTool {
        var t = tool
        let api = api
        let perform = tool.perform
        t.perform = { args, plan, scope in
            do {
                var out = try await perform(args, plan, scope)
                out.summary = await Self.namingText(out.summary, api: api)
                return out
            } catch is CancellationError { throw CancellationError() } catch {
                throw AppError(await Self.namingText(error.localizedDescription, api: api))
            }
        }
        if let plan = tool.plan {
            t.plan = { args, scope in
                do {
                    var p = try await plan(args, scope)
                    var w: [String] = []
                    for x in p.warnings { w.append(await Self.namingText(x, api: api)) }
                    p.warnings = w
                    return p
                } catch is CancellationError { throw CancellationError() } catch {
                    throw AppError(await Self.namingText(error.localizedDescription, api: api))
                }
            }
        }
        return t
    }

    /// Names of records (15-char id → name), one query per object type; ids that can't be read are left out.
    static func recordNames(_ ids: [String], api: any SalesforceAPI) async -> [String: String] {
        var nameFields = namedObjects
        nameFields["Task"] = ["Subject"]; nameFields["Event"] = ["Subject"]
        var names: [String: String] = [:]
        for (type, group) in Dictionary(grouping: Set(ids.filter(SFIds.isValid)), by: { SFIds.objectType(of: $0) ?? "" }) {
            guard let fields = nameFields[type],
                  let rows = try? await api.queryAll("SELECT Id, \(fields.joined(separator: ", ")) FROM \(type) WHERE Id IN (\(SFIds.list(Array(group))))")
            else { continue }
            for r in rows {
                guard let i = r["Id"]?.string else { continue }
                let n = fields.compactMap { r[$0]?.string?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                if !n.isEmpty { names[String(i.prefix(15))] = n }
            }
        }
        return names
    }

    /// `text` with every record id replaced by the record's name, or by "a member", "a program", ….
    static func namingText(_ text: String, api: any SalesforceAPI) async -> String {
        let ids = RecordIdText.ids(in: text)
        guard !ids.isEmpty else { return text }
        let names = await recordNames(ids, api: api)
        return RecordIdText.replacing(text) { names[String($0.prefix(15))].map { "“\($0)”" } }
    }

    /// Links in the chat's tool lines show record names, never ids ("Opportunity 006…" → "Example Ministry 2027").
    func namingLinks(_ tool: AssistantTool) -> AssistantTool {
        var t = tool
        let perform = tool.perform, api = api
        t.perform = { args, plan, scope in
            var out = try await perform(args, plan, scope)
            out.links = await Self.namingLinks(out.links, api: api)
            return out
        }
        return t
    }

    /// Readable names for objects without a name field of their own.
    static let objectLabels = ["CampaignMember": "Program member", "OpportunityContactRole": "Contact role",
                               "Opportunity": "Host visit", "Campaign": "Program", "Lead": "Member"]

    /// Replaces link titles that contain the record's id with the record's name (or a plain label).
    static func namingLinks(_ links: [ToolLink], api: any SalesforceAPI) async -> [ToolLink] {
        func id(of l: ToolLink) -> String? {
            guard let last = l.url.split(separator: "/").last.map(String.init), SFIds.isValid(last),
                  l.title.contains(last) || l.title.contains(String(last.prefix(15))) else { return nil }
            return last
        }
        let ids = links.compactMap(id)
        guard !ids.isEmpty else { return links }
        let names = await recordNames(ids, api: api)
        return links.map { l in
            guard let i = id(of: l) else { return RecordIdText.ids(in: l.title).isEmpty ? l : ToolLink(title: RecordIdText.scrub(l.title), url: l.url) }
            if let n = names[String(i.prefix(15))] { return ToolLink(title: n, url: l.url) }
            let type = SFIds.objectType(of: i)
            return ToolLink(title: type.map { objectLabels[$0] ?? $0 } ?? "Record", url: l.url)
        }
    }

    /// The approval card shows names instead of record ids (people by first and last name; Accounts, Campaigns,
    /// Opportunities and users by name). The plan's payload keeps the ids.
    func showingNames(_ tool: AssistantTool) -> AssistantTool {
        guard let plan = tool.plan else { return tool }
        var t = tool
        let api = api
        t.plan = { args, scope in await Self.namingIds(in: try await plan(args, scope), api: api) }
        return t
    }

    /// Objects whose ids are replaced by names on the card, and how their name is read.
    static let namedObjects: [String: [String]] = [
        "Lead": ["FirstName", "LastName"], "Contact": ["FirstName", "LastName"],
        "Account": ["Name"], "Campaign": ["Name"], "Opportunity": ["Name"], "User": ["Name"],
    ]

    /// Replaces every row value that is exactly a record id of a named object with that record's name. Best
    /// effort: ids that can't be looked up stay as they are.
    static func namingIds(in plan: ActionPlan, api: any SalesforceAPI) async -> ActionPlan {
        func isId(_ s: String?) -> String? {
            guard let s, SFIds.isValid(s), let type = SFIds.objectType(of: s), namedObjects[type] != nil else { return nil }
            return s
        }
        let ids = Set(plan.rows.flatMap { [isId($0.record), isId($0.old), isId($0.new)].compactMap { $0 } })
        guard !ids.isEmpty else { return plan }
        var names: [String: String] = [:]   // 15-char id → name
        for (type, group) in Dictionary(grouping: ids, by: { SFIds.objectType(of: $0)! }) {
            let fields = namedObjects[type]!
            guard let rows = try? await api.queryAll("SELECT Id, \(fields.joined(separator: ", ")) FROM \(type) WHERE Id IN (\(SFIds.list(Array(group))))")
            else { continue }
            for r in rows {
                guard let id = r["Id"]?.string else { continue }
                let name = fields.compactMap { r[$0]?.string?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                if !name.isEmpty { names[String(id.prefix(15))] = name }
            }
        }
        func named(_ s: String?) -> String? {
            guard let s, let id = isId(s) else { return s }
            return names[String(id.prefix(15))] ?? s
        }
        var p = plan
        p.rows = plan.rows.map { r in
            var r = r
            r.record = named(r.record) ?? r.record
            r.old = named(r.old); r.new = named(r.new)
            return r
        }
        return p
    }

    // MARK: Read tools

    var describeTool: AssistantTool {
        .read("salesforce_describe",
              "Lists the fields of a Salesforce object (name, label, type, picklist values, whether it can be set). Without an object, lists the objects that can be queried.",
              schema: ["type": "object",
                       "properties": ["object": ["type": "string", "description": "API name, e.g. Opportunity. Omit to list objects."]],
                       "additionalProperties": false]) { [api, describes] args in
            if let object = args["object"]?.string, !object.isEmpty {
                guard SFIds.isValidName(object) else { throw AppError("Invalid object name \(object).") }
                let d = try await describes.describe(object, api: api)
                let blocked = SalesforceGuard.blockedFields
                let fields: [JSONValue] = (d["fields"]?.array ?? []).compactMap { f in
                    guard let name = f["name"]?.string, !blocked.contains(name.lowercased()) else { return nil }
                    var o: [String: JSONValue] = ["name": .string(name), "label": f["label"] ?? .null, "type": f["type"] ?? .null]
                    if f["createable"] == true { o["createable"] = true }
                    if f["updateable"] == true { o["updateable"] = true }
                    if f["nillable"] == false && f["createable"] == true && f["defaultedOnCreate"] != true { o["required"] = true }
                    if let refs = f["referenceTo"]?.array, !refs.isEmpty { o["referenceTo"] = .array(refs) }
                    if let rel = f["relationshipName"]?.string { o["relationshipName"] = .string(rel) }
                    let values = (f["picklistValues"]?.array ?? []).filter { $0["active"] != false }.compactMap { $0["value"] }
                    if !values.isEmpty { o["picklistValues"] = .array(values) }
                    return .object(o)
                }
                return ToolOutput(content: ["object": .string(object), "label": d["label"] ?? .null, "fields": .array(fields)],
                                  summary: "Described \(object) — \(fields.count) fields")
            }
            let g = try await api.describeGlobal()
            let objects: [JSONValue] = (g["sobjects"]?.array ?? []).compactMap { o in
                guard o["queryable"] == true, let name = o["name"]?.string,
                      !name.hasSuffix("History"), !name.hasSuffix("Share"), !name.hasSuffix("Feed"),
                      !name.hasSuffix("ChangeEvent") else { return nil }
                return ["name": .string(name), "label": o["label"] ?? .null]
            }
            return ToolOutput(content: ["objects": .array(objects)], summary: "Listed \(objects.count) objects")
        }
    }

    var queryTool: AssistantTool {
        .read("salesforce_query",
              "Runs a read-only SOQL query and returns the records with links. Without LIMIT at most \(Self.defaultLimit) rows are returned.",
              schema: ["type": "object",
                       "properties": ["soql": ["type": "string", "description": "A SOQL SELECT statement."]],
                       "required": ["soql"], "additionalProperties": false]) { [api] args in
            let raw = args["soql"]?.string ?? ""
            let soql = Self.withLimit(raw)
            guard soql.lowercased().hasPrefix("select") else { throw AppError("Only SELECT queries can be run.") }
            if let r = SalesforceGuard.refusal(soql: soql) { throw AppError(r) }
            let page = try await api.queryPage(soql)
            let records = (page["records"]?.array ?? []).map { Self.clean(SalesforceGuard.strip($0)) }
            let object = Self.fromObject(soql) ?? "records"
            let total = page["totalSize"]?.int ?? records.count
            var content: [String: JSONValue] = ["totalSize": .number(Double(total)), "records": .array(records)]
            if page["done"] == false || total > records.count { content["more"] = "Not all rows were returned; narrow the query or use LIMIT/OFFSET." }
            let links = records.prefix(10).compactMap { r -> ToolLink? in
                guard let id = r["Id"]?.string else { return nil }
                let person = [r["FirstName"]?.string, r["LastName"]?.string].compactMap { $0 }.joined(separator: " ")
                return ToolLink(title: r["Name"]?.string ?? r["Subject"]?.string ?? (person.isEmpty ? id : person), url: "\(api.instanceURL)/\(id)")
            }
            let isCount = records.isEmpty && soql.lowercased().contains("count()")
            return ToolOutput(content: .object(content),
                              summary: isCount ? "Counted \(object) — \(total)" : "Queried \(object) — \(records.count) record\(records.count == 1 ? "" : "s")",
                              links: links)
        }
    }

    /// Adds `LIMIT 200` to queries without a final LIMIT (not to COUNT() queries).
    static func withLimit(_ soql: String) -> String {
        var s = soql.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(";") { s.removeLast(); s = s.trimmingCharacters(in: .whitespaces) }
        let lower = s.lowercased()
        if lower.range(of: #"\blimit\s+\d+(\s+offset\s+\d+)?\s*$"#, options: .regularExpression) != nil { return s }
        if lower.range(of: #"^select\s+count\(\s*\)"#, options: .regularExpression) != nil { return s }
        return s + " LIMIT \(defaultLimit)"
    }

    /// The object after the top-level FROM.
    static func fromObject(_ soql: String) -> String? {
        guard let r = soql.range(of: #"(?i)\bfrom\s+([A-Za-z0-9_]+)"#, options: .regularExpression) else { return nil }
        return soql[r].split(whereSeparator: \.isWhitespace).last.map(String.init)
    }

    /// Drops Salesforce's `attributes` noise, keeping the record type once.
    static func clean(_ v: JSONValue) -> JSONValue {
        switch v {
        case .object(var o):
            o.removeValue(forKey: "attributes")
            return .object(o.mapValues(clean))
        case .array(let a): return .array(a.map(clean))
        default: return v
        }
    }

    // MARK: Write tools

    var createTool: AssistantTool {
        .write("salesforce_create",
               "Creates records of one object (at most \(Self.maxRecordsPerChange)). The user approves first. New records must be tied to the selected program, except Leads, Contacts and Accounts. Fill every field salesforce_describe marks as required.",
               schema: ["type": "object",
                        "properties": ["object": ["type": "string"],
                                       "records": ["type": "array", "items": ["type": "object"],
                                                   "description": "Field values per record, e.g. [{\"Name\": \"…\", \"CampaignId\": \"701…\"}]"]],
                        "required": ["object", "records"], "additionalProperties": false],
               plan: { [api, describes] args in
                   let object = try Self.objectName(args)
                   let records = args["records"]?.array?.compactMap(\.object) ?? []
                   guard !records.isEmpty else { throw AppError("No records given.") }
                   guard records.count <= Self.maxRecordsPerChange else { throw AppError("At most \(Self.maxRecordsPerChange) records per change.") }
                   let d = try await describes.describe(object, api: api)
                   let allFields = records.flatMap(\.keys)
                   try Self.checkFields(allFields, object: object, describe: d, flag: "createable")
                   try Self.checkRequired(records, object: object, describe: d)
                   let nameField = Self.nameField(d)
                   var rows: [ChangeRow] = []
                   for (i, r) in records.enumerated() {
                       let label = nameField.flatMap { r[$0]?.string } ?? "new record \(i + 1)"
                       for k in r.keys.sorted() { rows.append(ChangeRow(object: object, record: label, field: k, new: SFIds.display(r[k]))) }
                   }
                   let n = records.count
                   return ActionPlan(title: BillPersona.approvalTitle("create \(n) \(object) record\(n == 1 ? "" : "s")"),
                                     rows: rows,
                                     warnings: object == "Account" ? try await Self.sameNameWarnings(records, api: api) : [],
                                     targets: records.map { .new(system: "salesforce", object: object, fields: .object($0)) },
                                     payload: ["object": .string(object), "records": .array(records.map { .object($0) })])
               },
               run: { [api] _, plan in
                   let object = plan.payload["object"]?.string ?? ""
                   let records = (plan.payload["records"]?.array ?? []).compactMap(\.object).map { r -> JSONValue in
                       var r = r; r["attributes"] = ["type": .string(object)]; return .object(r)
                   }
                   let results = try await api.compositeCreate(records)
                   return Self.output(results, verb: "Created", object: object, api: api)
               })
    }

    /// One warning per new Account whose name already exists, so the user can decline a duplicate.
    static func sameNameWarnings(_ records: [[String: JSONValue]], api: any SalesforceAPI) async throws -> [String] {
        let names = Set(records.compactMap { $0["Name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }).sorted()
        var found = Set<String>()
        for start in stride(from: 0, to: names.count, by: 50) {
            let list = names[start..<min(start + 50, names.count)].map { "'\(SalesforceClient.esc($0))'" }.joined(separator: ",")
            for r in try await api.queryAll("SELECT Name FROM Account WHERE Name IN (\(list))") {
                if let n = r["Name"]?.string { found.insert(n) }
            }
        }
        return found.sorted().map { "An Account named “\($0)” already exists." }
    }

    /// Leads per conversion (each is one SOAP call).
    static let maxConversions = 25

    var convertLeadTool: AssistantTool {
        .write("salesforce_convert_lead",
               "Converts members (Leads) into Contacts with Salesforce's own lead conversion; no opportunity is created. Any Lead can be converted, also one outside the selected program. Give contactId to merge into an existing Contact; otherwise a new Contact is created, under accountId or an existing Account with the Lead's company name, else a new Account. Required Contact fields the Lead must bring (e.g. Greeting__c) can be given in leadFields; they are set on the Lead just before converting. Search for existing Contacts and Accounts first. The user approves first; a conversion cannot be undone.",
               schema: ["type": "object",
                        "properties": ["leads": ["type": "array", "items": [
                            "type": "object",
                            "properties": ["leadId": ["type": "string"],
                                           "accountId": ["type": "string", "description": "Existing Account for the new Contact (optional)"],
                                           "contactId": ["type": "string", "description": "Existing Contact to merge the Lead into (optional)"],
                                           "leadFields": ["type": "object", "description": "Values for required fields the new Contact takes from the Lead, e.g. {\"Greeting__c\": \"Dear Dr. Doe:\"}; set on the Lead just before converting (optional)"]],
                            "required": ["leadId"], "additionalProperties": false]]],
                        "required": ["leads"], "additionalProperties": false],
               plan: { [api, describes] args in
                   let items = args["leads"]?.array?.compactMap(\.object) ?? []
                   guard !items.isEmpty else { throw AppError("No leads given.") }
                   guard items.count <= Self.maxConversions else { throw AppError("At most \(Self.maxConversions) leads per conversion.") }
                   func optionalId(_ v: JSONValue?, _ type: String) throws -> String? {
                       guard let s = v?.string?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
                       guard SFIds.isValid(s), SFIds.objectType(of: s) == type else { throw AppError("Invalid \(type) id: \(s)") }
                       return s
                   }
                   var parsed: [(lead: String, account: String?, contact: String?, fields: [String: JSONValue])] = []
                   for i in items {
                       guard let l = try optionalId(i["leadId"], "Lead") else { throw AppError("Missing leadId.") }
                       parsed.append((l, try optionalId(i["accountId"], "Account"), try optionalId(i["contactId"], "Contact"),
                                      i["leadFields"]?.object ?? [:]))
                   }
                   func key(_ id: String) -> String { String(id.prefix(15)) }
                   func byId(_ rs: [JSONValue]) -> [String: JSONValue] {
                       Dictionary(rs.compactMap { r in r["Id"]?.string.map { (key($0), r) } }, uniquingKeysWith: { a, _ in a })
                   }

                   // Required custom Contact fields the Lead carries over (e.g. Greeting__c) must be filled on the Lead.
                   let leadFields = Set(((try await describes.describe("Lead", api: api))["fields"]?.array ?? [])
                       .compactMap { $0["name"]?.string?.lowercased() })
                   let required = Self.requiredFields(try await describes.describe("Contact", api: api)).filter { $0.name.hasSuffix("__c") }
                   let carried = required.filter { leadFields.contains($0.name.lowercased()) }
                   let uncovered = required.filter { !leadFields.contains($0.name.lowercased()) }
                   // leadFields may only fill these carried fields (nothing else of the Lead is changed)
                   let carriedNames = Set(carried.map { $0.name.lowercased() })
                   for p in parsed {
                       let other = p.fields.keys.filter { !carriedNames.contains($0.lowercased()) }.sorted()
                       if !other.isEmpty {
                           throw AppError("leadFields may only contain fields the new Contact requires from the Lead (\(carried.map(\.name).joined(separator: ", "))), not \(other.joined(separator: ", ")).")
                       }
                   }

                   let select = (["Id", "Name", "Company", "IsConverted"] + carried.map(\.name)).joined(separator: ", ")
                   let leads = byId(try await api.queryAll("SELECT \(select) FROM Lead WHERE Id IN (\(SFIds.list(parsed.map(\.lead))))"))
                   let contactIds = parsed.compactMap(\.contact), accountIds = parsed.compactMap(\.account)
                   let contacts = contactIds.isEmpty ? [:] : byId(try await api.queryAll(
                       "SELECT Id, Name, AccountId, Account.Name FROM Contact WHERE Id IN (\(SFIds.list(contactIds)))"))
                   let accounts = accountIds.isEmpty ? [:] : byId(try await api.queryAll(
                       "SELECT Id, Name FROM Account WHERE Id IN (\(SFIds.list(accountIds)))"))

                   var rows: [ChangeRow] = [], warnings: [String] = [], targets: [RecordTarget] = [], payload: [JSONValue] = []
                   for p in parsed {
                       guard let l = leads[key(p.lead)] else { throw AppError("Lead \(p.lead) was not found.") }
                       let name = l["Name"]?.string ?? p.lead
                       if l["IsConverted"] == true { throw AppError("Lead \(name) is already converted.") }
                       var accountId = p.account
                       let contactLabel: String, accountLabel: String
                       if let c = p.contact {
                           guard let cr = contacts[key(c)] else { throw AppError("Contact \(c) was not found.") }
                           guard let ca = cr["AccountId"]?.string else {
                               throw AppError("Contact \(cr["Name"]?.string ?? c) has no Account; Salesforce can only merge a Lead into a Contact with an Account.")
                           }
                           if let a = accountId, !SFIds.same(a, ca) {
                               throw AppError("Contact \(cr["Name"]?.string ?? c) belongs to another Account than \(a).")
                           }
                           accountId = ca
                           contactLabel = "merged into existing Contact \(cr["Name"]?.string ?? c)"
                           accountLabel = cr["Account"]?["Name"]?.string ?? ca
                       } else {
                           func given(_ n: String) -> String? {
                               p.fields.first { $0.key.lowercased() == n.lowercased() }?.value.string?.trimmingCharacters(in: .whitespaces)
                           }
                           let missing = carried.filter { f in
                               (given(f.name) ?? l[f.name]?.string ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                           }
                           if !missing.isEmpty {
                               let names = missing.map { "\($0.name) (\($0.label))" }.joined(separator: ", ")
                               throw AppError("Lead \(name) has no \(names), which the new Contact requires. Give it in leadFields, e.g. {\"\(missing[0].name)\": \"…\"}, then convert.")
                           }
                           for f in carried {
                               if let v = given(f.name), !v.isEmpty {
                                   rows.append(ChangeRow(object: "Lead", record: name, field: f.name, old: l[f.name]?.string, new: v))
                               }
                           }
                           let company = (l["Company"]?.string ?? "").trimmingCharacters(in: .whitespaces)
                           if let a = accountId {
                               guard let ar = accounts[key(a)] else { throw AppError("Account \(a) was not found.") }
                               accountLabel = ar["Name"]?.string ?? a
                           } else if !company.isEmpty,
                                     case let found = try await api.queryAll("SELECT Id, Name FROM Account WHERE Name = '\(SalesforceClient.esc(company))' LIMIT 2"),
                                     found.count == 1, let id = found[0]["Id"]?.string {
                               accountId = id
                               accountLabel = "\(company) (existing)"
                           } else {
                               accountLabel = "new Account “\(company.isEmpty ? name : company)”"
                               warnings.append("Salesforce will create a new Account “\(company.isEmpty ? name : company)” for \(name).")
                           }
                           contactLabel = "new Contact"
                       }
                       rows.append(ChangeRow(object: "Lead", record: name, field: "Contact", old: "Lead", new: contactLabel))
                       rows.append(ChangeRow(object: "Lead", record: name, field: "Account", new: accountLabel))
                       // Any Lead may be converted, also outside the selected program (the user's decision); the
                       // conversion is still approved on the card.
                       var tf: [String: JSONValue] = ["LeadId": .string(p.lead)]
                       if let c = p.contact { tf["ContactId"] = .string(c) }
                       targets.append(.new(system: "salesforce", object: "LeadConversion", fields: .object(tf)))
                       var o: [String: JSONValue] = ["leadId": .string(p.lead), "name": .string(name)]
                       if p.contact == nil, !p.fields.isEmpty { o["leadFields"] = .object(p.fields) }
                       if let a = accountId { o["accountId"] = .string(a) }
                       if let c = p.contact { o["contactId"] = .string(c) }
                       payload.append(.object(o))
                   }
                   if !uncovered.isEmpty {
                       warnings.append("The Contact requires \(uncovered.map(\.label).joined(separator: ", ")), which Leads do not have; the conversion may fail.")
                   }
                   warnings.append("A conversion cannot be undone. The Lead's data is copied to the Contact by the org's lead field mapping; the Lead stays where it is (e.g. in its programs), marked as converted.")
                   let n = parsed.count
                   return ActionPlan(title: BillPersona.approvalTitle("convert \(n) member\(n == 1 ? "" : "s") into contact\(n == 1 ? "" : "s")"),
                                     rows: rows, warnings: warnings, targets: targets,
                                     payload: ["leads": .array(payload)])
               },
               run: { [api] _, plan in
                   var converted: [JSONValue] = [], failed: [JSONValue] = [], links: [ToolLink] = []
                   for item in plan.payload["leads"]?.array ?? [] {
                       let lead = item["leadId"]?.string ?? "", name = item["name"]?.string ?? lead
                       do {
                           if var f = item["leadFields"]?.object, !f.isEmpty {
                               f["Id"] = .string(lead); f["attributes"] = ["type": "Lead"]
                               let u = try await api.compositeUpdate([.object(f)])
                               guard u.first?["success"] == true else {
                                   let why = (u.first?["errors"]?.array ?? []).compactMap { $0["message"]?.string }.joined(separator: "; ")
                                   failed.append(["leadId": .string(lead), "error": .string("could not set the Lead's fields: \(why.isEmpty ? "failed" : why)")])
                                   continue
                               }
                           }
                           let r = try await api.convertLead(lead, accountId: item["accountId"]?.string, contactId: item["contactId"]?.string)
                           if r.success, let c = r.contactId {
                               converted.append(["leadId": .string(lead), "contactId": .string(c), "accountId": r.accountId.map { .string($0) } ?? .null])
                               if links.count < 10 { links.append(ToolLink(title: "Contact \(name)", url: "\(api.instanceURL)/\(c)")) }
                           } else {
                               failed.append(["leadId": .string(lead), "error": .string(r.errors.joined(separator: "; ").isEmpty ? "failed" : r.errors.joined(separator: "; "))])
                           }
                       } catch {
                           failed.append(["leadId": .string(lead), "error": .string(error.localizedDescription)])
                       }
                   }
                   var summary = "Converted \(converted.count) Lead\(converted.count == 1 ? "" : "s") into Contacts"
                   if !failed.isEmpty {
                       summary += ", \(failed.count) failed"
                       if let why = failed.first?["error"]?.string, why != "failed" { summary += " (\(why.count > 160 ? String(why.prefix(159)) + "…" : why))" }
                   }
                   return ToolOutput(content: ["converted": .array(converted), "failed": .array(failed)], summary: summary, links: links)
               })
    }

    var updateTool: AssistantTool {
        .write("salesforce_update",
               "Updates fields of existing records of one object (at most \(Self.maxRecordsPerChange)). The user approves first. Only records of the selected program can be changed.",
               schema: ["type": "object",
                        "properties": ["object": ["type": "string"],
                                       "updates": ["type": "array",
                                                   "items": ["type": "object",
                                                             "properties": ["id": ["type": "string"], "fields": ["type": "object"]],
                                                             "required": ["id", "fields"]]]],
                        "required": ["object", "updates"], "additionalProperties": false],
               plan: { [api, describes] args in
                   let object = try Self.objectName(args)
                   let updates: [(id: String, fields: [String: JSONValue])] = (args["updates"]?.array ?? []).compactMap { u in
                       guard let id = u["id"]?.string, let f = u["fields"]?.object, !f.isEmpty else { return nil }
                       return (id, f.filter { $0.key.lowercased() != "id" })
                   }
                   guard !updates.isEmpty else { throw AppError("No updates given.") }
                   guard updates.count <= Self.maxRecordsPerChange else { throw AppError("At most \(Self.maxRecordsPerChange) records per change.") }
                   let ids = updates.map(\.id)
                   guard ids.allSatisfy(SFIds.isValid) else { throw AppError("Invalid record id.") }
                   guard Set(ids.map { $0.prefix(15) }).count == ids.count else { throw AppError("Each record may appear only once.") }
                   let d = try await describes.describe(object, api: api)
                   let fieldNames = Set(updates.flatMap(\.fields.keys))
                   try Self.checkFields(Array(fieldNames), object: object, describe: d, flag: "updateable")
                   let nameField = Self.nameField(d)
                   let select = (Set(["Id"]).union(fieldNames).union(nameField.map { [$0] } ?? [])).sorted()
                   let current = try await api.queryPage("SELECT \(select.joined(separator: ", ")) FROM \(object) WHERE Id IN (\(SFIds.list(ids)))")
                   let byId = Dictionary((current["records"]?.array ?? []).compactMap { r in r["Id"]?.string.map { (String($0.prefix(15)), r) } },
                                         uniquingKeysWith: { a, _ in a })
                   var rows: [ChangeRow] = []
                   var targets: [RecordTarget] = []
                   for u in updates {
                       guard let rec = byId[String(u.id.prefix(15))] else { throw AppError("\(object) \(u.id) was not found.") }
                       let label = nameField.flatMap { rec[$0]?.string } ?? u.id
                       for k in u.fields.keys.sorted() {
                           rows.append(ChangeRow(object: object, record: label, field: k, old: SFIds.display(rec[k]), new: SFIds.display(u.fields[k])))
                       }
                       targets.append(.existing(system: "salesforce", object: object, id: u.id))
                       // Moving a record (e.g. a visit to another program): the destination must be in scope too.
                       let links = u.fields.filter { SalesforceScope.linkFields(for: object).contains($0.key) }
                       if !links.isEmpty { targets.append(.new(system: "salesforce", object: object, fields: .object(links))) }
                   }
                   let n = updates.count
                   return ActionPlan(title: BillPersona.approvalTitle("update \(n) \(object) record\(n == 1 ? "" : "s")"),
                                     rows: rows, targets: targets,
                                     payload: ["object": .string(object),
                                               "updates": .array(updates.map { ["id": .string($0.id), "fields": .object($0.fields)] })])
               },
               run: { [api] _, plan in
                   let object = plan.payload["object"]?.string ?? ""
                   let records: [JSONValue] = (plan.payload["updates"]?.array ?? []).compactMap { u in
                       guard let id = u["id"]?.string, var f = u["fields"]?.object else { return nil }
                       f["Id"] = .string(id); f["attributes"] = ["type": .string(object)]
                       return .object(f)
                   }
                   let results = try await api.compositeUpdate(records)
                   return Self.output(results, verb: "Updated", object: object, api: api)
               })
    }

    /// The only records Bill may delete: links between records, never the records themselves.
    static let removableRelationships: [String: String] = ["CampaignMember": "member of", "OpportunityContactRole": "contact role on"]

    var removeRelationshipTool: AssistantTool {
        .write("salesforce_remove_relationship",
               "Removes relationships only: members from the selected program (CampaignMember ids, 00v…) and contacts from its host visits (OpportunityContactRole ids, 00K…), at most \(Self.maxRecordsPerChange). The Lead, Contact, Account, program and host visit themselves stay; they can never be deleted. Query the CampaignMember or OpportunityContactRole ids first. The user approves first.",
               schema: ["type": "object",
                        "properties": ["ids": ["type": "array", "items": ["type": "string"],
                                               "description": "CampaignMember (00v…) or OpportunityContactRole (00K…) ids"]],
                        "required": ["ids"], "additionalProperties": false],
               plan: { [api] args in
                   let ids = (args["ids"]?.array ?? []).compactMap(\.string)
                   guard !ids.isEmpty else { throw AppError("No relationships given.") }
                   guard ids.count <= Self.maxRecordsPerChange else { throw AppError("At most \(Self.maxRecordsPerChange) relationships per change.") }
                   guard ids.allSatisfy(SFIds.isValid) else { throw AppError("Invalid record id.") }
                   guard Set(ids.map { $0.prefix(15) }).count == ids.count else { throw AppError("Each relationship may appear only once.") }
                   let types = ids.map { SFIds.objectType(of: $0) ?? "" }
                   let other = Set(types.filter { Self.removableRelationships[$0] == nil })
                   guard other.isEmpty else {
                       let what = other.map { $0.isEmpty ? "other records" : "\($0) records" }.sorted().joined(separator: ", ")
                       throw AppError("Only program members (CampaignMember) and contact roles (OpportunityContactRole) can be removed, not \(what). Leads, Contacts, Accounts, programs and host visits are never deleted.")
                   }
                   func key(_ id: String) -> String { String(id.prefix(15)) }
                   func byId(_ soql: String) async throws -> [String: JSONValue] {
                       let rs = try await api.queryPage(soql)["records"]?.array ?? []
                       return Dictionary(rs.compactMap { r in r["Id"]?.string.map { (key($0), r) } }, uniquingKeysWith: { a, _ in a })
                   }
                   func person(_ r: JSONValue?) -> String? {
                       guard let r else { return nil }
                       if let n = r["Name"]?.string, !n.isEmpty { return n }
                       let n = [r["FirstName"]?.string, r["LastName"]?.string].compactMap { $0 }.joined(separator: " ")
                       return n.isEmpty ? nil : n
                   }
                   let memberIds = zip(ids, types).filter { $0.1 == "CampaignMember" }.map(\.0)
                   let roleIds = zip(ids, types).filter { $0.1 == "OpportunityContactRole" }.map(\.0)
                   let members = memberIds.isEmpty ? [:] : try await byId(
                       "SELECT Id, CampaignId, Campaign.Name, LeadId, Lead.FirstName, Lead.LastName, ContactId, Contact.FirstName, Contact.LastName FROM CampaignMember WHERE Id IN (\(SFIds.list(memberIds)))")
                   let roles = roleIds.isEmpty ? [:] : try await byId(
                       "SELECT Id, Role, OpportunityId, Opportunity.Name, ContactId, Contact.FirstName, Contact.LastName FROM OpportunityContactRole WHERE Id IN (\(SFIds.list(roleIds)))")
                   var rows: [ChangeRow] = []
                   for (id, type) in zip(ids, types) {
                       if type == "CampaignMember" {
                           guard let r = members[key(id)] else { throw AppError("This program member was not found.") }
                           let who = person(r["Lead"]) ?? person(r["Contact"]) ?? "a member"
                           rows.append(ChangeRow(object: type, record: who, field: "member of",
                                                 old: r["Campaign"]?["Name"]?.string ?? "the program", new: "removed"))
                       } else {
                           guard let r = roles[key(id)] else { throw AppError("This contact role was not found.") }
                           let who = person(r["Contact"]) ?? "a contact"
                           let role = r["Role"]?.string.map { " (\($0))" } ?? ""
                           rows.append(ChangeRow(object: type, record: who, field: "contact role on",
                                                 old: (r["Opportunity"]?["Name"]?.string ?? "the host visit") + role, new: "removed"))
                       }
                   }
                   let n = ids.count
                   return ActionPlan(title: BillPersona.approvalTitle("remove \(n) relationship\(n == 1 ? "" : "s")"),
                                     rows: rows,
                                     warnings: ["Only the link is removed: the people, the program and the host visits stay. A member's attendance status on this program is lost."],
                                     targets: zip(ids, types).map { .existing(system: "salesforce", object: $1, id: $0) },
                                     payload: ["ids": .array(ids.map { .string($0) })])
               },
               run: { [api] _, plan in
                   let ids = (plan.payload["ids"]?.array ?? []).compactMap(\.string)
                   // checked again at run time: nothing but relationships is ever deleted
                   guard !ids.isEmpty, ids.allSatisfy({ Self.removableRelationships[SFIds.objectType(of: $0) ?? ""] != nil }) else {
                       throw AppError("Only program members and contact roles can be removed.")
                   }
                   let results = try await api.compositeDelete(ids)
                   return Self.output(results, verb: "Removed", object: "relationship", api: api, linkRecords: false)
               })
    }

    // MARK: Write helpers

    static func objectName(_ args: JSONValue) throws -> String {
        guard let o = args["object"]?.string, SFIds.isValidName(o) else { throw AppError("Invalid or missing object name.") }
        return o
    }

    static func nameField(_ describe: JSONValue) -> String? {
        (describe["fields"]?.array ?? []).first { $0["nameField"] == true }?["name"]?.string
    }

    /// Fields Salesforce requires on create (not nillable, no default) — missing ones are reported before the
    /// approval card, so Bill can fill them instead of the user approving a create that fails.
    static func requiredFields(_ d: JSONValue) -> [(name: String, label: String)] {
        (d["fields"]?.array ?? []).compactMap { f in
            guard f["createable"] == true, f["nillable"] == false, f["defaultedOnCreate"] != true,
                  f["type"]?.string != "boolean", let n = f["name"]?.string else { return nil }
            return (n, f["label"]?.string ?? n)
        }
    }

    static func checkRequired(_ records: [[String: JSONValue]], object: String, describe d: JSONValue) throws {
        let required = requiredFields(d)
        var missing: [String] = []
        for (n, label) in required {
            let lacking = records.filter { r in
                guard let v = r.first(where: { $0.key.lowercased() == n.lowercased() })?.value else { return true }
                return v == .null || v.string?.trimmingCharacters(in: .whitespaces).isEmpty == true
            }
            if !lacking.isEmpty { missing.append("\(n) (\(label))\(records.count > 1 ? " in \(lacking.count) of \(records.count) records" : "")") }
        }
        guard missing.isEmpty else {
            throw AppError("Required \(object) fields are missing: \(missing.joined(separator: ", ")). Fill them, then try again.")
        }
    }

    /// Fields must exist, be settable, and not be blocked.
    static func checkFields(_ fields: [String], object: String, describe d: JSONValue, flag: String) throws {
        let blocked = SalesforceGuard.blocked(in: fields)
        guard blocked.isEmpty else {
            throw AppError("Passport and emergency-contact fields cannot be written by Bill: \(blocked.joined(separator: ", ")).")
        }
        let known = Dictionary((d["fields"]?.array ?? []).compactMap { f in f["name"]?.string.map { ($0.lowercased(), f) } },
                               uniquingKeysWith: { a, _ in a })
        let unknown = fields.filter { known[$0.lowercased()] == nil }
        guard unknown.isEmpty else {
            throw AppError("\(object) has no field(s) \(Set(unknown).sorted().joined(separator: ", ")). Use salesforce_describe.")
        }
        let readOnly = fields.filter { known[$0.lowercased()]?[flag] != true }
        guard readOnly.isEmpty else {
            throw AppError("These \(object) fields cannot be set: \(Set(readOnly).sorted().joined(separator: ", ")).")
        }
    }

    static func output(_ results: [JSONValue], verb: String, object: String, api: any SalesforceAPI,
                       linkRecords: Bool = true) -> ToolOutput {
        let ok = results.filter { $0["success"] == true }
        let failed = results.enumerated().filter { $0.element["success"] != true }.map { i, r -> JSONValue in
            let msg = (r["errors"]?.array ?? []).map { e -> String in
                let code = e["statusCode"]?.string.map { "\($0): " } ?? ""
                let fields = (e["fields"]?.array ?? []).compactMap(\.string)
                return code + (e["message"]?.string ?? "") + (fields.isEmpty ? "" : " [\(fields.joined(separator: ", "))]")
            }.joined(separator: "; ")
            return ["index": .number(Double(i)), "id": r["id"] ?? .null, "error": .string(msg.isEmpty ? "failed" : msg)]
        }
        let ids = ok.compactMap { $0["id"]?.string }
        var summary = "\(verb) \(ids.count) \(object) record\(ids.count == 1 ? "" : "s")"
        if !failed.isEmpty {
            summary += ", \(failed.count) failed"
            // the first reason, so the chat and the audit trail show why
            if let why = failed.first?["error"]?.string, why != "failed" { summary += " (\(why.count > 160 ? String(why.prefix(159)) + "…" : why))" }
        }
        let links = linkRecords ? ids.prefix(10).map { ToolLink(title: "\(object) \($0)", url: "\(api.instanceURL)/\($0)") } : []
        return ToolOutput(content: ["succeeded": .array(ids.map { .string($0) }), "failed": .array(failed)],
                          summary: summary, links: links)
    }

    // MARK: Scope

    public func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        var out: [String] = []
        for r in try await SalesforceScope(api: api, programId: scope.programId).violations(targets) {
            out.append(await Self.namingText(r, api: api))
        }
        return out
    }
}

// MARK: - Scope rules

/// Which records belong to the selected program (see the plan, section 3b). Fails closed: anything that can't
/// be shown to belong to the program is out of scope.
struct SalesforceScope {
    let api: any SalesforceAPI
    let programId: String

    /// Fields that tie a record of `object` to a program; changing them moves the record, so the new values are
    /// checked like a new record.
    static func linkFields(for object: String) -> Set<String> {
        switch object {
        case "Opportunity", "CampaignMember": return ["CampaignId"]
        case "Campaign": return ["ParentId"]
        case "OpportunityContactRole": return ["OpportunityId"]
        case "Task", "Event": return ["WhatId", "WhoId"]
        default: return []
        }
    }

    func violations(_ targets: [RecordTarget]) async throws -> [String] {
        guard SFIds.isValid(programId) else { return targets.map { "\($0.label): the selected program has no valid id" } }
        var out: [String] = []
        // existing records, grouped by object
        var existing: [String: [String]] = [:]
        for t in targets {
            switch t {
            case let .existing(_, object, id):
                guard SFIds.isValid(id) else { out.append("\(object) \(id): invalid id"); continue }
                existing[object, default: []].append(id)
            case let .new(_, object, fields):
                if let reason = try await newRecordViolation(object: object, fields: fields) { out.append(reason) }
            }
        }
        for object in existing.keys.sorted() {
            let ids = existing[object]!
            let inScope = try await inScopeIds(object: object, ids: ids)
            for id in ids where !inScope.contains(String(id.prefix(15))) {
                out.append("\(object) \(id) does not belong to the selected program")
            }
        }
        return out
    }

    /// Ids (15-char) among `ids` that belong to the program.
    func inScopeIds(object: String, ids: [String]) async throws -> Set<String> {
        let list = SFIds.list(ids)
        let p = programId
        func rows(_ soql: String) async throws -> [JSONValue] { try await api.queryPage(soql)["records"]?.array ?? [] }
        func ids15(_ rs: [JSONValue], _ field: String) -> Set<String> {
            Set(rs.compactMap { $0[field]?.string.map { String($0.prefix(15)) } })
        }
        switch object {
        case "Campaign":
            let rs = try await rows("SELECT Id, ParentId FROM Campaign WHERE Id IN (\(list))")
            return Set(rs.filter { SFIds.same($0["Id"]?.string, p) || SFIds.same($0["ParentId"]?.string, p) }
                .compactMap { $0["Id"]?.string.map { String($0.prefix(15)) } })
        case "Opportunity":
            return ids15(try await rows("SELECT Id FROM Opportunity WHERE Id IN (\(list)) AND CampaignId = '\(p)'"), "Id")
        case "OpportunityContactRole":
            return ids15(try await rows("SELECT Id FROM OpportunityContactRole WHERE Id IN (\(list)) AND Opportunity.CampaignId = '\(p)'"), "Id")
        case "CampaignMember":
            return ids15(try await rows("SELECT Id FROM CampaignMember WHERE Id IN (\(list)) AND CampaignId = '\(p)'"), "Id")
        case "Lead":
            return ids15(try await rows("SELECT LeadId FROM CampaignMember WHERE CampaignId = '\(p)' AND LeadId IN (\(list))"), "LeadId")
        case "Contact":
            let members = ids15(try await rows("SELECT ContactId FROM CampaignMember WHERE CampaignId = '\(p)' AND ContactId IN (\(list))"), "ContactId")
            let roles = ids15(try await rows("SELECT ContactId FROM OpportunityContactRole WHERE Opportunity.CampaignId = '\(p)' AND ContactId IN (\(list))"), "ContactId")
            return members.union(roles)
        case "Task", "Event":
            let rs = try await rows("SELECT Id, WhatId, WhoId, Subject FROM \(object) WHERE Id IN (\(list))")
            var ok = Set<String>()
            for r in rs {
                guard let id = r["Id"]?.string else { continue }
                // the audit trail of Bill's chats is never changed or deleted by Bill
                if BillAudit.isAuditSubject(r["Subject"]?.string) { continue }
                let what = try await linkInScope(r["WhatId"]?.string)
                let who = try await linkInScope(r["WhoId"]?.string)
                if what || who { ok.insert(String(id.prefix(15))) }
            }
            return ok
        default:
            return []   // existing Accounts and every other object: read-only
        }
    }

    /// Whether a referenced record (by id) belongs to the program.
    func linkInScope(_ id: String?) async throws -> Bool {
        guard let id, SFIds.isValid(id), let type = SFIds.objectType(of: id),
              ["Campaign", "Opportunity", "Lead", "Contact"].contains(type) else { return false }
        return try await !inScopeIds(object: type, ids: [id]).isEmpty
    }

    func newRecordViolation(object: String, fields: JSONValue) async throws -> String? {
        func id(_ k: String) -> String? { fields[k]?.string }
        let p = programId
        let ok: Bool
        switch object {
        case "Opportunity", "CampaignMember":
            // A CampaignMember may name any existing Lead or Contact: adding a person to this program is allowed.
            ok = SFIds.same(id("CampaignId"), p)
        case "Campaign":
            ok = SFIds.same(id("ParentId"), p)
        case "OpportunityContactRole":
            let opp = id("OpportunityId")
            let inScope = try await linkInScope(opp)
            ok = inScope && SFIds.objectType(of: opp ?? "") == "Opportunity"
        case "LeadConversion":
            // Salesforce's lead conversion: allowed for any Lead and into any Contact
            ok = SFIds.objectType(of: id("LeadId") ?? "") == "Lead"
        case "Lead", "Contact", "Account":
            // New people and host organisations may be created regardless of the program (e.g. a new host official or an applicant);
            // adding them to the program is a separate CampaignMember / contact role / host visit, checked as usual.
            ok = true
        case "Task", "Event":
            // Every link given must point into the program, and at least one must be given.
            let what = id("WhatId"), who = id("WhoId")
            let whatOK = what == nil ? true : try await linkInScope(what)
            let whoOK = who == nil ? true : try await linkInScope(who)
            ok = (what != nil || who != nil) && whatOK && whoOK && !BillAudit.isAuditSubject(id("Subject"))
        default:
            ok = false
        }
        if ok { return nil }
        switch object {
        case "Opportunity", "CampaignMember": return "new \(object) must have CampaignId = the selected program"
        case "Campaign": return "a new Campaign must be a child of the selected program (ParentId)"
        case "OpportunityContactRole": return "new OpportunityContactRole must belong to a host visit of the selected program"
        case "Task", "Event": return "new \(object) must be linked (WhatId/WhoId) to records of the selected program, and its subject may not start with \"\(BillAudit.subjectPrefix)\" (reserved for the audit trail)"
        default: return "\(object) records are read-only for Bill"
        }
    }
}

// MARK: - Copy host visits

extension SalesforceIntegration {

    /// Copies host visits of another program into the **selected** program (there is no target argument, so
    /// Claude can't aim it elsewhere). Visits whose organisation or name already exists there are skipped.
    var copyHostVisitsTool: AssistantTool {
        .write("salesforce_copy_host_visits",
               "Copies host visits (Opportunities with their contact roles) from another program into the selected program, the usual way to start next year's tour: the stage starts at \(SFMap["hostVisit.stageIdentified"]), close dates move by the distance between the tours, and last year's outcome is noted in the description. Visits whose organisation is already a host of the selected program are skipped. Without visitIds, all visits of the source program are copied (also declined ones). The user approves first.",
               schema: ["type": "object",
                        "properties": ["sourceProgramId": ["type": "string", "description": "Campaign id of the program to copy from"],
                                       "visitIds": ["type": "array", "items": ["type": "string"],
                                                    "description": "Only these Opportunities of the source program (optional)"]],
                        "required": ["sourceProgramId"], "additionalProperties": false],
               scopedPlan: { [api] args, scope in
                   guard let scope else { throw AppError("No program is selected. The user must select the program to copy into first.") }
                   let sourceId = args["sourceProgramId"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
                   guard SFIds.isValid(sourceId) else { throw AppError("Invalid sourceProgramId.") }
                   guard !SFIds.same(sourceId, scope.programId) else {
                       throw AppError("The source is the selected program itself. Visits are copied from another program into the selected one.")
                   }
                   let visitIds = args["visitIds"]?.array?.compactMap(\.string)
                   if let visitIds {
                       guard !visitIds.isEmpty else { throw AppError("visitIds is empty. Leave it out to copy all visits.") }
                       guard visitIds.allSatisfy(SFIds.isValid) else { throw AppError("Invalid visit id.") }
                   }

                   let campaigns = try await api.queryAll("SELECT Id, Name, StartDate, EndDate FROM Campaign WHERE Id IN (\(SFIds.list([sourceId, scope.programId])))")
                   func program(_ id: String) -> JSONValue? { campaigns.first { SFIds.same($0["Id"]?.string, id) } }
                   guard let src = program(sourceId) else { throw AppError("Program \(sourceId) was not found.") }
                   guard let tgt = program(scope.programId) else { throw AppError("The selected program was not found in Salesforce.") }
                   func date(_ v: JSONValue?) -> Date? { v?.string.flatMap(ProgramCopy.dayFormatter.date(from:)) }
                   let source = HostVisitCopy.Program(id: src["Id"]?.string ?? sourceId, name: src["Name"]?.string ?? "", start: date(src["StartDate"]))
                   let target = HostVisitCopy.Program(id: tgt["Id"]?.string ?? scope.programId, name: tgt["Name"]?.string ?? scope.programName,
                                                      start: date(tgt["StartDate"]))
                   let fallbackClose = date(tgt["EndDate"]) ?? target.start ?? Date()

                   var prepared = try await HostVisitCopy.prepare(api: api, source: source, target: target, visitIds: visitIds,
                                                                  fallbackClose: fallbackClose)
                   if let visitIds {
                       let found = Set(prepared.visits.map { $0.sourceId.prefix(15) })
                       let missing = visitIds.filter { !found.contains($0.prefix(15)) }
                       guard missing.isEmpty else {
                           throw AppError("Not host visits of “\(source.name)”: \(missing.joined(separator: ", ")).")
                       }
                   }
                   guard !prepared.visits.isEmpty else { throw AppError("“\(source.name)” has no host visits to copy.") }

                   // skip organisations and names the selected program already has
                   let existing = try await api.queryAll("SELECT Name, AccountId FROM Opportunity WHERE CampaignId = '\(target.id)'")
                   let accounts = Set(existing.compactMap { $0["AccountId"]?.string?.prefix(15) })
                   let names = Set(existing.compactMap { $0["Name"]?.string?.lowercased() })
                   var skipped: [String] = []
                   prepared.visits.removeAll { v in
                       let dup = v.fields["AccountId"]?.string.map { accounts.contains($0.prefix(15)) } ?? false
                           || names.contains(v.name.lowercased())
                       if dup { skipped.append(v.sourceName) }
                       return dup
                   }
                   let kept = Set(prepared.visits.map(\.sourceId))
                   prepared.roles.removeAll { !kept.contains($0.sourceOpportunityId) }
                   guard !prepared.visits.isEmpty else {
                       throw AppError("All of these visits already exist in “\(target.name)”: \(skipped.joined(separator: ", ")).")
                   }
                   guard prepared.visits.count <= Self.maxRecordsPerChange else {
                       throw AppError("\(prepared.visits.count) visits are more than \(Self.maxRecordsPerChange) per change. Pass visitIds in batches.")
                   }

                   let rows = prepared.visits.map { v -> ChangeRow in
                       let roles = prepared.roles(of: v).count
                       let close = v.fields["CloseDate"]?.string ?? "—"
                       return ChangeRow(object: "Opportunity", record: v.name, field: "copied from",
                                        old: "\(v.sourceName) (\(v.sourceStage))",
                                        new: "\(v.fields["StageName"]?.string ?? ""), close \(close), \(roles) contact role\(roles == 1 ? "" : "s")")
                   }
                   var warnings = ["Attendees, files and tasks are not copied."]
                   if !skipped.isEmpty {
                       warnings.insert("Skipped, already in “\(target.name)”: \(skipped.joined(separator: ", ")).", at: 0)
                   }
                   let n = prepared.visits.count
                   // Contact roles are not targets: they attach only to the visits this change creates.
                   return ActionPlan(title: BillPersona.approvalTitle("copy \(n) host visit\(n == 1 ? "" : "s") from “\(source.name)” into “\(target.name)”"),
                                     rows: rows, warnings: warnings,
                                     targets: prepared.visits.map { .new(system: "salesforce", object: "Opportunity", fields: $0.fields) },
                                     payload: prepared.json)
               },
               run: { [api] _, plan in
                   let prepared = try HostVisitCopy.Prepared(json: plan.payload)
                   let r = try await HostVisitCopy.execute(prepared, api: api)
                   var summary = "Copied \(r.visits.count) host visit\(r.visits.count == 1 ? "" : "s") with \(r.contactRoles) contact role\(r.contactRoles == 1 ? "" : "s")"
                   if !r.failed.isEmpty { summary += ", \(r.failed.count) failed" }
                   return ToolOutput(
                       content: ["created": .array(r.visits.map { ["id": .string($0.id), "name": .string($0.name)] }),
                                 "contactRoles": .number(Double(r.contactRoles)),
                                 "failed": .array(r.failed.map { .string($0) })],
                       summary: summary,
                       links: r.visits.prefix(10).map { ToolLink(title: $0.name, url: "\(api.instanceURL)/\($0.id)") })
               })
    }
}
