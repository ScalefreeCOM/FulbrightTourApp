import Foundation

public struct SFRecordRef: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case lead = "Lead", contact = "Contact", account = "Account", user = "User"
        /// Name shown in the app, as labelled in the Fulbright org's Salesforce UI.
        public var displayName: String {
            switch self { case .lead: "member"; case .contact: "contact"; case .account: "organization"; case .user: "user" }
        }
    }
    public let kind: Kind
    public let id: String
    public let name: String
    public let email: String
    public let accountId: String?
    public let accountName: String?
    /// Contact marked as VIP in Salesforce (official role or the person visited).
    public var vip: Bool
    /// Salutation stored on the Contact (Greeting__c), used as the first line of replies.
    public var greeting: String?

    public init(kind: Kind, id: String, name: String, email: String, accountId: String?, accountName: String?,
                vip: Bool = false, greeting: String? = nil) {
        self.kind = kind; self.id = id; self.name = name; self.email = email
        self.accountId = accountId; self.accountName = accountName; self.vip = vip; self.greeting = greeting
    }
}

public struct SFUpdateResult: Sendable {
    public let id: String
    public let success: Bool
    public let message: String
}

/// Field names / picklist values from the Salesforce mapping.
enum F {
    static var city: String { SFMap["program.city"] }
    static var folder: String { SFMap["program.driveFolder"] }
    static var agenda: String { SFMap["program.agendaDocument"] }
    static var kb: String { SFMap["program.knowledgeBase"] }
    static var feedbackForm: String { SFMap["program.feedbackForm"] }
    static var feedbackResponses: String { SFMap["program.feedbackResponses"] }
    static var feedbackReport: String { SFMap["program.feedbackReport"] }
    static var programType: String { SFMap["program.type"] }
    static var studyTourType: String { SFMap["program.studyTourTypeValue"] }
    static var followUpType: String { SFMap["program.followUpTypeValue"] }
    static var stageDeclined: String { SFMap["hostVisit.stageDeclined"] }
    static var phase: String { SFMap["task.phase"] }
    static var open: String { SFMap["task.openValue"] }
    static var completed: String { SFMap["task.completedValue"] }
    static var priority: String { SFMap["task.priorityValue"] }
    static var emailSubtype: String { SFMap["task.emailSubtypeValue"] }
    static var attendance: String { SFMap["programMember.attendanceStatus"] }
    static var attending: String { SFMap["programMember.attendingValue"] }
    static var memberStatus: String { SFMap["programMember.status"] }
    static var newMemberStatus: String { SFMap["programMember.newMemberStatusValue"] }
    static var visitStart: String { SFMap["hostVisit.visitStart"] }
    static var visitEnd: String { SFMap["hostVisit.visitEnd"] }
    static var deadline: String { SFMap["hostVisit.listDeadline"] }
    static var visitLocation: String { SFMap["hostVisit.location"] }
    static var recipient: String { SFMap["hostVisit.recipient"] }
    static var recipientRel: String { SFMap["hostVisit.recipientRelationship"] }
    static var greeting: String { SFMap["contact.greeting"] }
    static var vip: String { SFMap["contact.vip"] }
}

/// Salesforce REST client: OAuth 2.0 web-server flow with PKCE and loopback redirect.
public final class SalesforceClient: @unchecked Sendable {
    public var settings: SalesforceSettings
    private var accessToken: String?

    public init(settings: SalesforceSettings) { self.settings = settings }

    public var isConnected: Bool { Keychain.get(Keychain.Key.sfRefresh) != nil }
    public var instanceURL: String { Keychain.get(Keychain.Key.sfInstance) ?? "" }
    private var redirectURI: String { "http://localhost:\(settings.callbackPort)/callback" }
    private var base: String { "\(instanceURL)/services/data/\(settings.apiVersion)" }

    // MARK: Auth

    public func connect(openURL: @escaping (URL) -> Void) async throws {
        guard !settings.effectiveClientId.isEmpty else { throw AppError("Enter the Salesforce Consumer Key in Settings first.") }
        let pkce = PKCE()
        var c = URLComponents(string: settings.loginURL + "/services/oauth2/authorize")!
        c.queryItems = [.init(name: "response_type", value: "code"),
                        .init(name: "client_id", value: settings.effectiveClientId),
                        .init(name: "redirect_uri", value: redirectURI),
                        .init(name: "code_challenge", value: pkce.challenge),
                        .init(name: "code_challenge_method", value: "S256"),
                        .init(name: "scope", value: "api refresh_token")]
        let url = c.url!
        let q = try await LoopbackReceiver(port: settings.callbackPort).waitForCode { openURL(url) }
        guard let code = q["code"] else { throw AppError("No authorization code received") }
        try await token(["grant_type": "authorization_code", "code": code, "client_id": settings.effectiveClientId,
                         "redirect_uri": redirectURI, "code_verifier": pkce.verifier])
    }

    public func disconnect() {
        accessToken = nil
        Keychain.set(nil, for: Keychain.Key.sfRefresh)
        Keychain.set(nil, for: Keychain.Key.sfInstance)
    }

    private let refreshLock = NSLock()
    private var refreshTask: Task<Void, Error>?

    /// Renews the session. Only one renewal runs at a time: parallel requests (e.g. at start-up) wait for it
    /// instead of sending their own — Salesforce rejects concurrent token requests for the same refresh token.
    private func refresh() async throws {
        let task: Task<Void, Error> = refreshLock.withLock {
            if let running = refreshTask { return running }
            let t = Task { try await self.performRefresh() }
            refreshTask = t
            return t
        }
        defer { refreshLock.withLock { if refreshTask == task { refreshTask = nil } } }
        try await task.value
    }

    /// Forgets the current session so the next request signs in again with the saved login ("Reconnect").
    public func resetSession() { accessToken = nil }

    private func performRefresh() async throws {
        guard let rt = Keychain.get(Keychain.Key.sfRefresh) else { throw AppError("Salesforce is not connected.") }
        let params = ["grant_type": "refresh_token", "refresh_token": rt, "client_id": settings.effectiveClientId]
        do {
            do {
                try await token(params)
            } catch let e as APIError where e.status == 400 && !e.body.contains("invalid_grant") {
                // transient rejection (e.g. a concurrent request from another app instance): one retry after a pause
                try await Task.sleep(for: .seconds(1.5))
                try await token(params)
            }
        } catch let e as APIError where e.body.contains("invalid_grant") {
            // Sign-in expired or was revoked (refresh-token policy, password change, admin): sign out cleanly.
            disconnect()
            throw AppError("Your Salesforce sign-in has expired. Open Settings → Connections and click Connect… again.")
        }
    }

    private func token(_ params: [String: String]) async throws {
        var req = URLRequest(url: URL(string: settings.loginURL + "/services/oauth2/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = HTTP.formBody(params)
        let obj = try HTTP.json(try await HTTP.send(req, service: "Salesforce auth")) as? [String: Any] ?? [:]
        accessToken = obj["access_token"] as? String
        if let rt = obj["refresh_token"] as? String { Keychain.set(rt, for: Keychain.Key.sfRefresh) }
        if let inst = obj["instance_url"] as? String { Keychain.set(inst, for: Keychain.Key.sfInstance) }
    }

    // MARK: Core request

    @discardableResult
    public func call(_ method: String, _ path: String, body: Any? = nil, retry: Bool = true) async throws -> Any {
        if accessToken == nil { try await refresh() }
        let urlString = path.hasPrefix("/services") ? instanceURL + path : base + path
        guard let url = URL(string: urlString) else { throw AppError("Bad URL \(urlString)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(accessToken ?? "")", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            return try HTTP.json(try await HTTP.send(req, service: "Salesforce"))
        } catch let e as APIError where e.status == 401 && retry {
            try await refresh()
            return try await call(method, path, body: body, retry: false)
        }
    }

    public func query(_ soql: String) async throws -> [[String: Any]] {
        var c = URLComponents()
        c.queryItems = [.init(name: "q", value: soql)]
        var path = "/query?" + (c.percentEncodedQuery ?? "")
        var rows: [[String: Any]] = []
        while true {
            let obj = try await call("GET", path) as? [String: Any] ?? [:]
            rows += obj["records"] as? [[String: Any]] ?? []
            guard let next = obj["nextRecordsUrl"] as? String else { break }
            path = next
        }
        return rows
    }

    /// `SELECT COUNT() …` → totalSize.
    public func count(_ soql: String) async throws -> Int {
        var c = URLComponents()
        c.queryItems = [.init(name: "q", value: soql)]
        let obj = try await call("GET", "/query?" + (c.percentEncodedQuery ?? "")) as? [String: Any] ?? [:]
        return obj["totalSize"] as? Int ?? 0
    }

    /// Attendees = members of the program whose Attendance Status is "Attending" (Invited/Applied/Cancelled excluded).
    /// The one definition used for the attendee count, the member list, data checks and host lists.
    static func attendingMembers(_ campaignId: String) -> String {
        "SELECT LeadId FROM CampaignMember WHERE CampaignId = '\(esc(campaignId))' AND LeadId != null AND \(F.attendance) = '\(F.attending)'"
    }

    /// Number of attendees (see `attendingMembers`).
    public func memberCount(campaignId: String) async throws -> Int {
        try await count("SELECT COUNT() FROM Lead WHERE IsConverted = false AND Id IN (\(Self.attendingMembers(campaignId)))")
    }

    /// Attendees with at least one empty identity-document field (birth date, citizenship, ID type, number, expiry, issuing country).
    public func incompletePassportCount(campaignId: String) async throws -> Int {
        let available = try await fieldNames(of: "Lead")
        let fields = ParticipantField.allCases.filter(\.isPassportData).map { settings.field($0) }.filter(available.contains)
        guard !fields.isEmpty, !campaignId.isEmpty else { return 0 }
        let anyEmpty = fields.map { "\($0) = null" }.joined(separator: " OR ")
        return try await count("SELECT COUNT() FROM Lead WHERE IsConverted = false AND (\(anyEmpty)) AND Id IN (\(Self.attendingMembers(campaignId)))")
    }

    /// All members of the program with data in these fields — whatever their attendance status (for the deletion).
    public func programLeadIdsWithData(campaignId: String, in fields: [ParticipantField]) async throws -> [String] {
        guard !fields.isEmpty, !campaignId.isEmpty else { return [] }
        return try await query("""
            SELECT Id FROM Lead WHERE IsConverted = false AND \(anyFilled(fields)) \
            AND Id IN (SELECT LeadId FROM CampaignMember WHERE CampaignId = '\(Self.esc(campaignId))' AND LeadId != null)
            """).compactMap { $0["Id"] as? String }
    }

    public static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    private static func likeEsc(_ s: String) -> String {
        esc(s).replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    public func recordURL(_ id: String) -> URL? { URL(string: "\(instanceURL)/\(id)") }

    // MARK: Campaigns & Leads

    public func campaigns() async throws -> [(id: String, name: String)] {
        // Study tours = programs of type "Study Tour" with a start date. This works whether tours are top-level
        // or children of an umbrella program, and hides the umbrella and thank-you mailings (no start date).
        // Past (inactive) tours stay listed, e.g. for the wrap-up and deleting passport data after the tour.
        return try await query("SELECT Id, Name FROM Campaign WHERE \(F.programType) = '\(Self.esc(F.studyTourType))' AND StartDate != null ORDER BY StartDate DESC LIMIT 200")
            .map { ($0["Id"] as? String ?? "", $0["Name"] as? String ?? "") }
    }

    // MARK: Tour storage on the program (Campaign)

    public struct ProgramRecord: Sendable {
        public var id: String
        public var name: String
        public var startDate: Date?
        public var endDate: Date?
        public var city: String?
        public var folder: String?
        public var agenda: String?
        public var feedbackForm: String? = nil
        public var feedbackResponses: String? = nil
        public var feedbackReport: String? = nil
    }

    /// Custom schema the app relies on — derived from the Salesforce mapping.
    public static var requiredSchema: [(object: String, field: String)] { SFMap.customFields }

    private var describeCache: [String: Set<String>] = [:]

    public func fieldNames(of object: String) async throws -> Set<String> {
        if let c = describeCache[object] { return c }
        let d = try await call("GET", "/sobjects/\(object)/describe") as? [String: Any] ?? [:]
        let names = Set((d["fields"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        describeCache[object] = names
        return names
    }

    /// "Object.Field" entries of the metadata package that are not deployed (or not visible to this user).
    public func missingSchema() async throws -> [String] { try await schemaReport().ids }

    /// Checks every field of the mapping (`SFFieldCatalog`) against the org. Fields this user cannot see are
    /// looked up in the Tooling API to tell "not created" from "created, but no field access".
    public func schemaReport() async throws -> SFSchemaReport {
        describeCache = [:]
        var absent: [SFFieldCatalog.Field] = []
        for f in SFFieldCatalog.fields where !(try await fieldNames(of: f.object)).contains(f.name) { absent.append(f) }
        let existing = (try? await existingCustomFields(absent.filter(\.isCustom))) ?? []
        return SFSchemaReport(missing: absent.map {
            .init(field: $0, problem: existing.contains($0.fullName.lowercased()) ? .noAccess : .notCreated)
        })
    }

    /// "Object.Field__c" (lower-cased, metadata object) of the given custom fields that exist in the org.
    func existingCustomFields(_ fields: [SFFieldCatalog.Field]) async throws -> Set<String> {
        guard !fields.isEmpty else { return [] }
        let objects = Set(fields.map(\.metadataObject)).map { "'\(Self.esc($0))'" }.joined(separator: ", ")
        let names = Set(fields.map { "'\(Self.esc(String($0.name.dropLast(3))))'" }).joined(separator: ", ")
        let rows = try await toolingQuery("SELECT DeveloperName, TableEnumOrId FROM CustomField WHERE TableEnumOrId IN (\(objects)) AND DeveloperName IN (\(names))")
        return Set(rows.compactMap { r in
            guard let t = r["TableEnumOrId"] as? String, let d = r["DeveloperName"] as? String else { return nil }
            return "\(t).\(d)__c".lowercased()
        })
    }

    func toolingQuery(_ soql: String) async throws -> [[String: Any]] {
        var c = URLComponents()
        c.queryItems = [.init(name: "q", value: soql)]
        let obj = try await call("GET", "/tooling/query?" + (c.percentEncodedQuery ?? "")) as? [String: Any] ?? [:]
        return obj["records"] as? [[String: Any]] ?? []
    }

    /// Permission set that gives the team access to the study-tour fields (same as in the metadata package).
    public static let permissionSetName = "Fulbright_Study_Tours"

    public struct FieldCreation: Sendable {
        public var created: [String] = []
        public var granted: [String] = []
        public var failed: [(field: String, message: String)] = []
        public var assignedToMe = false
    }

    /// Creates the missing custom fields (Tooling API), gives the permission set read/edit access to them and
    /// assigns the permission set to the signed-in user. Needs "Customize Application" and
    /// "Manage Profiles and Permission Sets". Standard fields are skipped (they need a different mapping).
    public func createFields(_ missing: [SFSchemaReport.Missing], knowledgeBaseURL: String) async throws -> FieldCreation {
        var out = FieldCreation()
        var ready: [SFFieldCatalog.Field] = []
        for m in missing where m.canCreate {
            if m.problem == .noAccess { ready.append(m.field); continue }
            do {
                try await call("POST", "/tooling/sobjects/CustomField",
                               body: ["FullName": m.field.fullName,
                                      "Metadata": SFFieldCatalog.metadata(m.field, knowledgeBaseURL: knowledgeBaseURL)])
                out.created.append(m.field.id); ready.append(m.field)
            } catch {
                // created by someone else in the meantime → only access is missing
                if "\(error.localizedDescription)".localizedCaseInsensitiveContains("DUPLICATE") { ready.append(m.field) }
                else { out.failed.append((m.field.id, error.localizedDescription)) }
            }
        }
        guard !ready.isEmpty else { describeCache = [:]; return out }

        let permSetId = try await ensurePermissionSet()
        let existing = try await query("SELECT Id, Field FROM FieldPermissions WHERE ParentId = '\(Self.esc(permSetId))'")
        let byField = Dictionary(existing.compactMap { r in (r["Field"] as? String).map { ($0.lowercased(), r["Id"] as? String ?? "") } },
                                 uniquingKeysWith: { a, _ in a })
        for f in ready {
            // activity fields need access on both Task and Event
            let targets = f.metadataObject == "Activity" ? ["Task", "Event"] : [f.object]
            var ok = false
            for obj in targets {
                let fieldName = "\(obj).\(f.name)"
                let access: [String: Any] = ["PermissionsRead": true, "PermissionsEdit": true]
                do {
                    if let id = byField[fieldName.lowercased()], !id.isEmpty {
                        try await call("PATCH", "/sobjects/FieldPermissions/\(id)", body: access)
                    } else {
                        try await call("POST", "/sobjects/FieldPermissions",
                                       body: access.merging(["ParentId": permSetId, "SobjectType": obj, "Field": fieldName]) { a, _ in a })
                    }
                    if obj == f.object { ok = true }
                } catch where obj != f.object {
                    continue   // Event access is a bonus
                } catch {
                    out.failed.append((f.id, "Created, but access could not be granted: \(error.localizedDescription)"))
                }
            }
            if ok { out.granted.append(f.id) }
        }
        if let me = try await currentUserId() {
            let n = try await count("SELECT COUNT() FROM PermissionSetAssignment WHERE AssigneeId = '\(Self.esc(me))' AND PermissionSetId = '\(Self.esc(permSetId))'")
            if n == 0 {
                try await call("POST", "/sobjects/PermissionSetAssignment", body: ["AssigneeId": me, "PermissionSetId": permSetId])
                out.assignedToMe = true
            }
        }
        describeCache = [:]
        return out
    }

    private func ensurePermissionSet() async throws -> String {
        let rows = try await query("SELECT Id FROM PermissionSet WHERE Name = '\(Self.esc(Self.permissionSetName))' LIMIT 1")
        if let id = rows.first?["Id"] as? String { return id }
        let r = try await call("POST", "/sobjects/PermissionSet", body: [
            "Name": Self.permissionSetName, "Label": "Fulbright Study Tours",
            "Description": "Access to the study tour fields used by the Fulbright Study Tours app. Assign to every team member.",
        ]) as? [String: Any]
        guard let id = r?["id"] as? String else { throw AppError("Could not create the permission set \(Self.permissionSetName)") }
        return id
    }

    /// May the signed-in user create fields? ("Customize Application" through profile or permission set.)
    public func canCustomizeApplication() async throws -> Bool {
        guard let uid = try await currentUserId() else { return false }
        return try await count("SELECT COUNT() FROM PermissionSetAssignment WHERE AssigneeId = '\(Self.esc(uid))' AND PermissionSet.PermissionsCustomizeApplication = true") > 0
    }

    public func loadProgram(_ id: String) async throws -> ProgramRecord {
        let available = try await fieldNames(of: "Campaign")
        let optional = [F.city, F.folder, F.agenda, F.feedbackForm, F.feedbackResponses, F.feedbackReport].filter(available.contains)
        let rows = try await query("SELECT \((["Id", "Name", "StartDate", "EndDate"] + optional).joined(separator: ", ")) FROM Campaign WHERE Id = '\(Self.esc(id))' LIMIT 1")
        guard let r = rows.first else { throw AppError("Program \(id) not found in the database") }
        func v(_ k: String) -> String? { (r[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return ProgramRecord(id: id, name: r["Name"] as? String ?? "",
                             startDate: v("StartDate").flatMap(Self.dayFormatter.date(from:)),
                             endDate: v("EndDate").flatMap(Self.dayFormatter.date(from:)),
                             city: available.contains(F.city) ? (r[F.city] as? String ?? "") : nil,
                             folder: v(F.folder), agenda: v(F.agenda), feedbackForm: v(F.feedbackForm),
                             // "" = field deployed but empty (a team mate removed the link)
                             feedbackResponses: available.contains(F.feedbackResponses) ? (r[F.feedbackResponses] as? String ?? "") : nil,
                             feedbackReport: available.contains(F.feedbackReport) ? (r[F.feedbackReport] as? String ?? "") : nil)
    }

    /// Name, dates and city of the program.
    public func saveProgramBasics(_ id: String, name: String, start: Date, end: Date, city: String) async throws {
        var f: [String: Any] = ["Name": String(name.prefix(80)), "StartDate": Self.dayFormatter.string(from: start),
                                "EndDate": Self.dayFormatter.string(from: end)]
        if (try await fieldNames(of: "Campaign")).contains(F.city) { f[F.city] = String(city.prefix(80)) }
        try await call("PATCH", "/sobjects/Campaign/\(id)", body: f)
    }

    // MARK: Checklist (Tasks on the program with the phase field)

    public func checklist(programId: String) async throws -> [TaskItem] {
        guard (try await fieldNames(of: "Task")).contains(F.phase) else { return [] }
        let rows = try await query("""
            SELECT Id, Subject, ActivityDate, Status, OwnerId, Owner.Name, Description, \(F.phase) \
            FROM Task WHERE WhatId = '\(Self.esc(programId))' AND \(F.phase) != null ORDER BY ActivityDate, Subject
            """)
        return rows.compactMap { r in
            guard let phase = (r[F.phase] as? String).flatMap(PhaseID.init(salesforceValue:)) else { return nil }
            var t = TaskItem(phase: phase, title: r["Subject"] as? String ?? "", role: "", offsetDays: 0)
            t.salesforceId = r["Id"] as? String
            t.done = (r["Status"] as? String) == F.completed
            t.ownerId = r["OwnerId"] as? String
            t.ownerName = (r["Owner"] as? [String: Any])?["Name"] as? String
            t.dueDate = (r["ActivityDate"] as? String).flatMap(Self.dayFormatter.date(from:))
            t.notes = r["Description"] as? String ?? ""
            return t
        }
    }

    public static func taskFields(_ t: TaskItem, due: Date, programId: String?) -> [String: Any] {
        var f: [String: Any] = ["Subject": String(t.title.prefix(255)), "ActivityDate": dayFormatter.string(from: due),
                                "Status": t.done ? F.completed : F.open, "Priority": F.priority,
                                F.phase: t.phase.salesforceValue, "Description": t.notes]
        if let programId { f["WhatId"] = programId }
        if let o = t.ownerId { f["OwnerId"] = o }
        return f
    }

    public func createChecklistTask(_ t: TaskItem, due: Date, programId: String) async throws -> String {
        try await create("Task", Self.taskFields(t, due: due, programId: programId))
    }

    public func updateTask(_ id: String, fields: [String: Any]) async throws {
        try await call("PATCH", "/sobjects/Task/\(id)", body: fields)
    }

    public func deleteTask(_ id: String) async throws {
        do { try await call("DELETE", "/sobjects/Task/\(id)") } catch let e as APIError where e.status == 404 {}
    }

    // MARK: Users

    public func activeUsers() async throws -> [(id: String, name: String, email: String)] {
        try await query("SELECT Id, Name, Email FROM User WHERE IsActive = true AND UserType = 'Standard' ORDER BY Name LIMIT 500")
            .map { ($0["Id"] as? String ?? "", $0["Name"] as? String ?? "", ($0["Email"] as? String ?? "").lowercased()) }
    }

    public func currentUserId() async throws -> String? {
        (try await call("GET", "/services/oauth2/userinfo") as? [String: Any])?["user_id"] as? String
    }

    public func createProgram(name: String, start: Date, end: Date, city: String = "") async throws -> String {
        var f: [String: Any] = ["Name": String(name.prefix(80)), "IsActive": true, F.programType: F.studyTourType,
                                "StartDate": Self.dayFormatter.string(from: start), "EndDate": Self.dayFormatter.string(from: end),
                                KnowledgeBase.programField: KnowledgeBase.defaultURL]
        let available = try await fieldNames(of: "Campaign")
        if !available.contains(KnowledgeBase.programField) { f[KnowledgeBase.programField] = nil }   // not deployed yet
        if available.contains(F.city), !city.isEmpty { f[F.city] = String(city.prefix(80)) }
        return try await create("Campaign", f)
    }

    // MARK: Copy a program (next year's tour)

    /// Fields this user may set when creating a record of the object.
    public func creatableFields(of object: String) async throws -> Set<String> {
        try await creatableFieldsAndCheckboxes(of: object).creatable
    }

    /// Creatable fields, and which of them are checkboxes.
    public func creatableFieldsAndCheckboxes(of object: String) async throws -> (creatable: Set<String>, checkboxes: Set<String>) {
        let d = try await call("GET", "/sobjects/\(object)/describe") as? [String: Any] ?? [:]
        let fields = (d["fields"] as? [[String: Any]] ?? []).filter { $0["createable"] as? Bool == true }
        return (Set(fields.compactMap { $0["name"] as? String }),
                Set(fields.filter { $0["type"] as? String == "boolean" }.compactMap { $0["name"] as? String }))
    }

    /// What copying the program would bring over.
    public func previewProgramCopy(_ programId: String) async throws -> ProgramCopy.Preview {
        let id = Self.esc(programId)
        var p = ProgramCopy.Preview()
        let opps = try await query("SELECT Id, StageName FROM Opportunity WHERE CampaignId = '\(id)'")
        p.visits = opps.count
        p.declined = opps.filter { $0["StageName"] as? String == F.stageDeclined }.count
        p.contactRoles = try await count("SELECT COUNT() FROM OpportunityContactRole WHERE Opportunity.CampaignId = '\(id)'")
        let oppIds = opps.compactMap { $0["Id"] as? String }
        if !oppIds.isEmpty {
            p.files = try await count("SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId IN (\(oppIds.map { "'\(Self.esc($0))'" }.joined(separator: ",")))")
        }
        p.memberStatuses = try await query("SELECT Label FROM CampaignMemberStatus WHERE CampaignId = '\(id)' ORDER BY SortOrder")
            .compactMap { $0["Label"] as? String }
        return p
    }

    /// Copies the program (not its documents), its campaign member statuses, all host visits (also declined ones)
    /// with their contact roles. Attendees, files, tasks and child campaigns are not copied.
    public func copyProgram(_ sourceId: String, name: String, start: Date, end: Date) async throws -> ProgramCopy.Result {
        let sid = Self.esc(sourceId)
        let campaignFields = try await creatableFields(of: "Campaign")
        let readable = try await fieldNames(of: "Campaign")
        let campaignSelect = (Set(["Id", "Name", "StartDate", "ParentId"]).union(campaignFields.intersection(readable))).sorted()
        guard let source = try await query("SELECT \(campaignSelect.joined(separator: ", ")) FROM Campaign WHERE Id = '\(sid)' LIMIT 1").first else {
            throw AppError("Program \(sourceId) not found in the database")
        }
        let oldName = source["Name"] as? String ?? ""
        let newName = name.trimmingCharacters(in: .whitespaces)
        if try await count("SELECT COUNT() FROM Campaign WHERE Name = '\(Self.esc(newName))'") > 0 {
            throw AppError("A program named “\(newName)” already exists.")
        }
        var result = ProgramCopy.Result()
        result.programId = try await create("Campaign", ProgramCopy.campaignFields(
            source: source, creatable: campaignFields, name: newName, start: start, end: end,
            knowledgeBaseURL: KnowledgeBase.defaultURL))

        // member statuses (Invited, Applied, Attending …): the new campaign only has the defaults
        let wanted = try await query("SELECT Label, SortOrder, IsDefault, HasResponded FROM CampaignMemberStatus WHERE CampaignId = '\(sid)' ORDER BY SortOrder")
        let present = try await query("SELECT Id, Label FROM CampaignMemberStatus WHERE CampaignId = '\(Self.esc(result.programId))'")
        let presentLabels = Set(present.compactMap { $0["Label"] as? String })
        var nextSort = 100
        for s in wanted {
            guard let label = s["Label"] as? String, !presentLabels.contains(label) else { continue }
            do {
                _ = try await create("CampaignMemberStatus", ["CampaignId": result.programId, "Label": label,
                                                              "HasResponded": s["HasResponded"] as? Bool ?? false,
                                                              "SortOrder": nextSort])
                nextSort += 1; result.statuses += 1
            } catch { result.failed.append("Member status \(label): \(error.localizedDescription)") }
        }
        if let def = wanted.first(where: { $0["IsDefault"] as? Bool == true })?["Label"] as? String,
           let row = try await query("SELECT Id, IsDefault FROM CampaignMemberStatus WHERE CampaignId = '\(Self.esc(result.programId))' AND Label = '\(Self.esc(def))' LIMIT 1").first,
           row["IsDefault"] as? Bool != true, let rid = row["Id"] as? String {
            try? await call("PATCH", "/sobjects/CampaignMemberStatus/\(rid)", body: ["IsDefault": true])
        }

        // host visits, including declined ones
        let (oppCreatable, oppCheckboxes) = try await creatableFieldsAndCheckboxes(of: "Opportunity")
        let oppReadable = try await fieldNames(of: "Opportunity")
        let oppSelect = Set(["Id", "Name", "StageName", "CloseDate", "Description"]).union(oppCreatable.intersection(oppReadable)).sorted()
        let opps = try await query("SELECT \(oppSelect.joined(separator: ", ")) FROM Opportunity WHERE CampaignId = '\(sid)' ORDER BY Name")
        let shift = ProgramCopy.shiftDays(from: (source["StartDate"] as? String).flatMap(Self.dayFormatter.date(from:)) ?? start, to: start)
        var newIdFor: [String: String] = [:]
        for start in stride(from: 0, to: opps.count, by: 200) {
            let chunk = Array(opps[start..<min(start + 200, opps.count)])
            let records: [[String: Any]] = chunk.map {
                var f = ProgramCopy.opportunityFields(source: $0, creatable: oppCreatable, checkboxes: oppCheckboxes, programId: result.programId,
                                                      oldProgramName: oldName, newProgramName: newName, shiftDays: shift, fallbackClose: end)
                f["attributes"] = ["type": "Opportunity"]
                return f
            }
            let resp = try await call("POST", "/composite/sobjects", body: ["allOrNone": false, "records": records]) as? [[String: Any]] ?? []
            for (i, r) in resp.enumerated() where i < chunk.count {
                if r["success"] as? Bool == true, let nid = r["id"] as? String, let oid = chunk[i]["Id"] as? String {
                    newIdFor[oid] = nid; result.visits += 1
                } else {
                    let msg = ((r["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "failed"
                    result.failed.append("\(chunk[i]["Name"] as? String ?? "Visit"): \(msg)")
                }
            }
        }

        // the people of each visit
        if !newIdFor.isEmpty {
            let list = newIdFor.keys.sorted().map { "'\(Self.esc($0))'" }.joined(separator: ",")
            let roles = try await query("SELECT OpportunityId, ContactId, Role, IsPrimary FROM OpportunityContactRole WHERE OpportunityId IN (\(list))")
            for start in stride(from: 0, to: roles.count, by: 200) {
                let chunk = Array(roles[start..<min(start + 200, roles.count)])
                let records: [[String: Any]] = chunk.compactMap { r in
                    guard let o = r["OpportunityId"] as? String, let n = newIdFor[o], let c = r["ContactId"] as? String else { return nil }
                    var f: [String: Any] = ["attributes": ["type": "OpportunityContactRole"], "OpportunityId": n, "ContactId": c,
                                            "IsPrimary": r["IsPrimary"] as? Bool ?? false]
                    if let role = r["Role"] as? String, !role.isEmpty { f["Role"] = role }
                    return f
                }
                guard !records.isEmpty else { continue }
                let resp = try await call("POST", "/composite/sobjects", body: ["allOrNone": false, "records": records]) as? [[String: Any]] ?? []
                for r in resp {
                    if r["success"] as? Bool == true { result.contactRoles += 1 }
                    else { result.failed.append("Contact role: " + (((r["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "failed")) }
                }
            }
        }
        describeCache = [:]
        return result
    }

    /// The program's knowledge base document URL (nil if the field is empty or not deployed yet).
    public func knowledgeBaseURL(programId: String) async throws -> String? {
        do {
            let rows = try await query("SELECT \(KnowledgeBase.programField) FROM Campaign WHERE Id = '\(Self.esc(programId))' LIMIT 1")
            let v = rows.first?[KnowledgeBase.programField] as? String
            return (v?.isEmpty ?? true) ? nil : v
        } catch let e as APIError where e.body.contains("INVALID_FIELD") || e.body.contains("No such column") {
            return nil
        }
    }

    /// Drive folder and agenda links of a program (nil = not set / fields not deployed).
    public func programLinks(programId: String) async throws -> (folder: String?, agenda: String?) {
        do {
            let r = try await query("SELECT \(F.folder), \(F.agenda) FROM Campaign WHERE Id = '\(Self.esc(programId))' LIMIT 1").first ?? [:]
            func v(_ k: String) -> String? { (r[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            return (v(F.folder), v(F.agenda))
        } catch let e as APIError where e.body.contains("INVALID_FIELD") || e.body.contains("No such column") {
            return (nil, nil)
        }
    }

    public func setProgramLinks(programId: String, folder: String, agenda: String?) async throws {
        var f: [String: Any] = [F.folder: folder]
        if let agenda { f[F.agenda] = agenda }
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: f)
    }

    /// Link to the tour's feedback form (Google Form edit URL).
    public func setFeedbackFormURL(programId: String, url: String) async throws {
        try await setProgramLink(programId: programId, field: F.feedbackForm, url: url)
    }

    /// Writes a link (or nil to clear it) into a URL field of the program; fails if the field is not deployed.
    public func setProgramLink(programId: String, field: String, url: String?) async throws {
        guard (try await fieldNames(of: "Campaign")).contains(field) else {
            throw AppError("The field \(field) is not deployed on Program yet — deploy the metadata package (salesforce/deploy.sh).")
        }
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [field: url.map { $0 as Any } ?? NSNull()])
    }

    public func setKnowledgeBaseURL(programId: String, url: String) async throws {
        try await call("PATCH", "/sobjects/Campaign/\(programId)", body: [KnowledgeBase.programField: url])
    }

    /// Salesforce Date fields are calendar days: format/parse in the user's time zone (local midnight),
    /// matching what the date pickers produce — avoids off-by-one days around UTC.
    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Child programs (campaigns) of the tour's main program.
    public func childCampaigns(parentId: String) async throws -> [(id: String, name: String)] {
        try await query("SELECT Id, Name FROM Campaign WHERE ParentId = '\(Self.esc(parentId))' ORDER BY CreatedDate")
            .map { ($0["Id"] as? String ?? "", $0["Name"] as? String ?? "") }
    }

    /// Creates an additional program (Campaign) under the tour's main program.
    public func createCampaign(name: String, parentId: String?) async throws -> String {
        var f: [String: Any] = ["Name": String(name.prefix(80)), "IsActive": true]
        if let parentId, !parentId.isEmpty { f["ParentId"] = parentId }
        return try await create("Campaign", f)
    }

    // MARK: Follow-up campaigns (thank-you letter to hosts, survey to attendees)

    /// The people of the tour's host visits: every contact role on the program's Opportunities plus the
    /// attendee-list recipient. Declined visits are left out. Program members (Leads) are never included.
    public func hostVisitPeople(programId: String) async throws -> [FollowUpCampaign.Person] {
        let opps = try await query("""
            SELECT Id, Account.Name, \(F.recipient), \(F.recipientRel).Name, \(F.recipientRel).Email \
            FROM Opportunity WHERE CampaignId = '\(Self.esc(programId))' AND StageName != '\(Self.esc(F.stageDeclined))'
            """)
        guard !opps.isEmpty else { return [] }
        var people: [FollowUpCampaign.Person] = []
        var org: [String: String] = [:]
        for o in opps {
            guard let id = o["Id"] as? String else { continue }
            org[id] = (o["Account"] as? [String: Any])?["Name"] as? String ?? ""
            if let cid = o[F.recipient] as? String, let r = o[F.recipientRel] as? [String: Any] {
                people.append(.init(id: cid, isLead: false, name: r["Name"] as? String ?? "",
                                    email: r["Email"] as? String ?? "", organization: org[id] ?? ""))
            }
        }
        let list = org.keys.sorted().map { "'\(Self.esc($0))'" }.joined(separator: ",")
        for r in try await query("SELECT OpportunityId, ContactId, Contact.Name, Contact.Email FROM OpportunityContactRole WHERE OpportunityId IN (\(list)) ORDER BY Contact.LastName") {
            guard let cid = r["ContactId"] as? String, let c = r["Contact"] as? [String: Any] else { continue }
            people.append(.init(id: cid, isLead: false, name: c["Name"] as? String ?? "", email: c["Email"] as? String ?? "",
                                organization: org[r["OpportunityId"] as? String ?? ""] ?? ""))
        }
        return FollowUpCampaign.unique(people)
    }

    /// The attendees of the program: members (Leads) whose attendance status is "Attending".
    public func attendeePeople(programId: String) async throws -> [FollowUpCampaign.Person] {
        let rows = try await query("SELECT LeadId, Lead.Name, Lead.Email, Lead.Company FROM CampaignMember WHERE CampaignId = '\(Self.esc(programId))' AND LeadId != null AND \(F.attendance) = '\(Self.esc(F.attending))' ORDER BY Lead.LastName")
        return FollowUpCampaign.unique(rows.compactMap { r in
            guard let id = r["LeadId"] as? String else { return nil }
            let l = r["Lead"] as? [String: Any]
            return .init(id: id, isLead: true, name: l?["Name"] as? String ?? "", email: l?["Email"] as? String ?? "",
                         organization: l?["Company"] as? String ?? "")
        })
    }

    /// Creates (or reuses) the follow-up campaign as a child of the program and adds its people as members.
    /// Running it again only adds people who are not members yet.
    public func syncFollowUpCampaign(_ kind: FollowUpCampaign.Kind, programId: String, programName: String,
                                     detail: String = "") async throws -> FollowUpCampaign.Result {
        guard !programId.isEmpty else { throw AppError("Select the tour's program first") }
        let people = kind == .thankYou ? try await hostVisitPeople(programId: programId) : try await attendeePeople(programId: programId)
        let name = FollowUpCampaign.name(kind, programName: programName)
        let existing = try await query("SELECT Id FROM Campaign WHERE ParentId = '\(Self.esc(programId))' AND Name = '\(Self.esc(name))' LIMIT 1")
        var result = FollowUpCampaign.Result(kind: kind, campaignId: existing.first?["Id"] as? String ?? "", name: name, people: people)
        if result.campaignId.isEmpty {
            var f: [String: Any] = ["Name": name, "ParentId": programId, "IsActive": true,
                                    "Description": FollowUpCampaign.description(kind, programName: programName, programId: programId, detail: detail)]
            if !F.followUpType.isEmpty { f[F.programType] = F.followUpType }
            result.campaignId = try await create("Campaign", f)
            result.created = true
        }
        let members = Set(try await query("SELECT ContactId, LeadId FROM CampaignMember WHERE CampaignId = '\(Self.esc(result.campaignId))'")
            .flatMap { [$0["ContactId"] as? String, $0["LeadId"] as? String].compactMap { $0 } })
        let toAdd = people.filter { !members.contains($0.id) }
        for start in stride(from: 0, to: toAdd.count, by: 200) {
            let chunk = Array(toAdd[start..<min(start + 200, toAdd.count)])
            let records: [[String: Any]] = chunk.map {
                ["attributes": ["type": "CampaignMember"], "CampaignId": result.campaignId, ($0.isLead ? "LeadId" : "ContactId"): $0.id]
            }
            let resp = try await call("POST", "/composite/sobjects", body: ["allOrNone": false, "records": records]) as? [[String: Any]] ?? []
            for (i, r) in resp.enumerated() where i < chunk.count {
                if r["success"] as? Bool == true { result.added += 1; continue }
                let msg = ((r["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "failed"
                result.failed.append("\(chunk[i].name): \(msg)")
            }
        }
        result.alreadyMembers = people.count - toAdd.count
        return result
    }

    public func addContactToCampaign(contactId: String, campaignId: String) async throws {
        do { _ = try await create("CampaignMember", ["ContactId": contactId, "CampaignId": campaignId]) }
        catch let e as APIError where e.body.contains("DUPLICATE_VALUE") || e.body.contains("already") {}
    }

    private var leadFieldCache: Set<String>?

    /// Lead fields that exist in the org (new fields may not be deployed yet).
    public func leadFieldNames() async throws -> Set<String> {
        if let c = leadFieldCache { return c }
        let d = try await call("GET", "/sobjects/Lead/describe") as? [String: Any] ?? [:]
        let names = Set((d["fields"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        leadFieldCache = names
        return names
    }

    public func leads(campaignId: String) async throws -> [Participant] {
        let available = try await fieldNames(of: "Lead")
        let mapped = ParticipantField.allCases.filter { available.contains(settings.field($0)) }
        let select = (["Id"] + mapped.map { settings.field($0) }).joined(separator: ", ")
        var whereClause = "IsConverted = false"
        if !campaignId.isEmpty {
            whereClause += " AND Id IN (\(Self.attendingMembers(campaignId)))"
        }
        if !settings.leadFilter.trimmingCharacters(in: .whitespaces).isEmpty {
            whereClause += " AND (\(settings.leadFilter))"
        }
        guard !campaignId.isEmpty || !settings.leadFilter.isEmpty else {
            throw AppError("Link the tour program in the Setup phase, or set a member filter in Settings.")
        }
        let rows = try await query("SELECT \(select) FROM Lead WHERE \(whereClause) ORDER BY LastName")
        return rows.map { row in
            var v: [ParticipantField: String] = [:]
            for f in ParticipantField.allCases {
                if let s = row[settings.field(f)] as? String { v[f] = s }
                else if let n = row[settings.field(f)] as? NSNumber { v[f] = n.stringValue }
            }
            return Participant(id: row["Id"] as? String ?? "", values: v)
        }
    }

    /// Updates Lead fields. A `nil` value clears the field. Batches of 200 (composite API limit).
    public func updateLeads(_ updates: [String: [ParticipantField: String?]]) async throws -> [SFUpdateResult] {
        var results: [SFUpdateResult] = []
        let items = Array(updates)
        for chunkStart in stride(from: 0, to: items.count, by: 200) {
            let chunk = items[chunkStart..<min(chunkStart + 200, items.count)]
            let records: [[String: Any]] = chunk.map { id, fields in
                var r: [String: Any] = ["attributes": ["type": "Lead"], "id": id]
                for (f, v) in fields { r[settings.field(f)] = v.map { $0 as Any } ?? NSNull() }
                return r
            }
            let resp = try await call("PATCH", "/composite/sobjects", body: ["allOrNone": false, "records": records]) as? [[String: Any]] ?? []
            for (i, r) in resp.enumerated() {
                let errs = (r["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }.joined(separator: "; ")
                results.append(SFUpdateResult(id: r["id"] as? String ?? chunk[chunk.startIndex + i].key,
                                              success: r["success"] as? Bool ?? false, message: errs))
            }
        }
        return results
    }

    // MARK: Permissions & org-wide scrub

    /// True if the signed-in user has "Modify All Data" (via profile or permission set).
    public func hasModifyAllData() async throws -> Bool {
        let info = try await call("GET", "/services/oauth2/userinfo") as? [String: Any] ?? [:]
        guard let uid = info["user_id"] as? String else { return false }
        let n = try await count("SELECT COUNT() FROM PermissionSetAssignment WHERE AssigneeId = '\(Self.esc(uid))' AND PermissionSet.PermissionsModifyAllData = true")
        return n > 0
    }

    private func anyFilled(_ fields: [ParticipantField]) -> String {
        "(" + fields.map { "\(settings.field($0)) != null" }.joined(separator: " OR ") + ")"
    }

    public func leadIdsWithData(in fields: [ParticipantField]) async throws -> [String] {
        guard !fields.isEmpty else { return [] }
        return try await query("SELECT Id FROM Lead WHERE IsConverted = false AND \(anyFilled(fields))").compactMap { $0["Id"] as? String }
    }

    public func convertedLeadCountWithData(in fields: [ParticipantField]) async throws -> Int {
        guard !fields.isEmpty else { return 0 }
        return try await count("SELECT COUNT() FROM Lead WHERE IsConverted = true AND \(anyFilled(fields))")
    }

    // MARK: Host visits (Opportunities on the program)

    /// Writes an agenda change back to the host visit (time and meeting address), so the database stays the truth.
    public func updateVisitTime(_ opportunityId: String, start: Date, end: Date, location: String) async throws {
        let iso = ISO8601DateFormatter()
        var f: [String: Any] = [F.visitStart: iso.string(from: start), F.visitEnd: iso.string(from: end)]
        if try await fieldNames(of: "Opportunity").contains(F.visitLocation) { f[F.visitLocation] = location.isEmpty ? NSNull() : location }
        try await call("PATCH", "/sobjects/Opportunity/\(opportunityId)", body: f)
    }

    public func hostVisits(programId: String) async throws -> [HostVisit] {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        func dt(_ v: Any?) -> Date? { (v as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) } }
        let hasLocation = try await fieldNames(of: "Opportunity").contains(F.visitLocation)
        let rows = try await query("""
            SELECT Id, Name, StageName, AccountId, Account.Name, \(F.visitStart), \(F.visitEnd), \(F.deadline), \
            \(F.recipient), \(F.recipientRel).Name, \(F.recipientRel).Email, \
            \(F.recipientRel).\(F.greeting), Account.BillingStreet, Account.BillingPostalCode, Account.BillingCity, \
            Account.BillingCountry\(hasLocation ? ", \(F.visitLocation)" : "") \
            FROM Opportunity WHERE CampaignId = '\(Self.esc(programId))' \
            ORDER BY \(F.visitStart) NULLS LAST, Name
            """)
        let ids = rows.compactMap { $0["Id"] as? String }
        let speakers = try await vipSpeakers(opportunityIds: ids)
        let documents = try await attachedDocuments(on: ids)
        return rows.map { r in
            let rec = r[F.recipientRel] as? [String: Any]
            let acc = r["Account"] as? [String: Any]
            let own = (r[F.visitLocation] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let id = r["Id"] as? String ?? ""
            var v = HostVisit(id: id, name: r["Name"] as? String ?? "", stage: r["StageName"] as? String ?? "",
                             accountId: r["AccountId"] as? String, organization: (r["Account"] as? [String: Any])?["Name"] as? String ?? "",
                             visitStart: dt(r[F.visitStart]), visitEnd: dt(r[F.visitEnd]),
                             listDeadline: (r[F.deadline] as? String).flatMap(Self.dayFormatter.date(from:)),
                             recipientId: r[F.recipient] as? String,
                             recipientName: rec?["Name"] as? String ?? "", recipientEmail: rec?["Email"] as? String ?? "",
                             recipientGreeting: rec?[F.greeting] as? String ?? "")
            v.location = own.isEmpty ? Self.address(acc) : own
            v.speakers = speakers[id] ?? []
            v.documents = documents[id] ?? []
            return v
        }
    }

    /// "Street, Postal code City, Country" from an Account's billing address.
    static func address(_ acc: [String: Any]?) -> String {
        func v(_ k: String) -> String { (acc?[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let city = [v("BillingPostalCode"), v("BillingCity")].filter { !$0.isEmpty }.joined(separator: " ")
        return [v("BillingStreet").replacingOccurrences(of: "\n", with: ", "), city, v("BillingCountry")]
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// VIP contacts linked to the visits as contact roles — the speakers ("Name, Title"), per Opportunity.
    func vipSpeakers(opportunityIds ids: [String]) async throws -> [String: [String]] {
        guard !ids.isEmpty, try await hasContactVIP() else { return [:] }
        let list = ids.map { "'\(Self.esc($0))'" }.joined(separator: ",")
        var out: [String: [String]] = [:]
        for r in try await query("SELECT OpportunityId, Contact.Name, Contact.Title FROM OpportunityContactRole WHERE OpportunityId IN (\(list)) AND Contact.\(F.vip) = true ORDER BY IsPrimary DESC, Contact.LastName") {
            guard let oid = r["OpportunityId"] as? String, let c = r["Contact"] as? [String: Any], let name = c["Name"] as? String else { continue }
            let title = (c["Title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            out[oid, default: []].append(title.isEmpty ? name : "\(name), \(title)")
        }
        return out
    }

    /// Files attached to the visits except the attendee-list spreadsheets — e.g. the host's own agenda.
    func attachedDocuments(on ids: [String]) async throws -> [String: [SalesforceFile]] {
        guard !ids.isEmpty else { return [:] }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let list = ids.map { "'\(Self.esc($0))'" }.joined(separator: ",")
        var out: [String: [SalesforceFile]] = [:]
        for r in try await query("""
            SELECT LinkedEntityId, ContentDocumentId, ContentDocument.LatestPublishedVersionId, ContentDocument.Title, \
            ContentDocument.FileExtension, ContentDocument.ContentModifiedDate FROM ContentDocumentLink WHERE LinkedEntityId IN (\(list))
            """) {
            guard let oid = r["LinkedEntityId"] as? String, let d = r["ContentDocument"] as? [String: Any],
                  let vid = d["LatestPublishedVersionId"] as? String else { continue }
            let ext = (d["FileExtension"] as? String ?? "").lowercased()
            if ["xlsx", "xlsm"].contains(ext) { continue }   // attendee-list forms are handled separately
            var f = SalesforceFile(id: vid, title: d["Title"] as? String ?? "Attachment", fileExtension: ext,
                                   modified: (d["ContentModifiedDate"] as? String).flatMap(iso.date(from:)))
            f.documentId = r["ContentDocumentId"] as? String ?? ""
            out[oid, default: []].append(f)
        }
        return out
    }

    /// Excel files attached to a record (newest first) — the host's attendee-list template.
    public func spreadsheets(on recordId: String) async throws -> [SalesforceFile] {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try await query("""
            SELECT ContentDocument.LatestPublishedVersionId, ContentDocument.Title, ContentDocument.FileExtension, \
            ContentDocument.ContentModifiedDate FROM ContentDocumentLink WHERE LinkedEntityId = '\(Self.esc(recipientSafe(recordId)))'
            """).compactMap { r in
            guard let d = r["ContentDocument"] as? [String: Any], let ext = (d["FileExtension"] as? String)?.lowercased(),
                  ["xlsx", "xlsm"].contains(ext), let vid = d["LatestPublishedVersionId"] as? String else { return nil }
            return SalesforceFile(id: vid, title: d["Title"] as? String ?? "Attachment", fileExtension: ext,
                                  modified: (d["ContentModifiedDate"] as? String).flatMap(iso.date(from:)))
        }.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    private func recipientSafe(_ id: String) -> String { id.filter { $0.isLetter || $0.isNumber } }

    /// Binary content of a file version.
    public func download(versionId: String, retry: Bool = true) async throws -> Data {
        if accessToken == nil { try await refresh() }
        var req = URLRequest(url: URL(string: "\(base)/sobjects/ContentVersion/\(versionId)/VersionData")!)
        req.setValue("Bearer \(accessToken ?? "")", forHTTPHeaderField: "Authorization")
        do { return try await HTTP.send(req, service: "Salesforce file") }
        catch let e as APIError where e.status == 401 && retry {
            try await refresh()
            return try await download(versionId: versionId, retry: false)
        }
    }

    // MARK: Accounts & Contacts (hosts)

    public func searchAccounts(_ text: String) async throws -> [(id: String, name: String, website: String)] {
        let t = Self.likeEsc(text)
        return try await query("SELECT Id, Name, Website FROM Account WHERE Name LIKE '%\(t)%' ORDER BY Name LIMIT 50")
            .map { ($0["Id"] as? String ?? "", $0["Name"] as? String ?? "", $0["Website"] as? String ?? "") }
    }

    public func contacts(accountId: String) async throws -> [HostContact] {
        try await query("SELECT Id, Name, Email, Title FROM Contact WHERE AccountId = '\(Self.esc(accountId))' ORDER BY LastName")
            .map { HostContact(id: $0["Id"] as? String ?? "", name: $0["Name"] as? String ?? "",
                               email: $0["Email"] as? String ?? "", title: $0["Title"] as? String ?? "") }
    }

    // MARK: Duplicate-safe lookups

    /// Finds existing Leads/Contacts with this email address.
    public func findPeople(email: String) async throws -> [SFRecordRef] {
        let e = Self.esc(email.lowercased())
        let leads = try await query("SELECT Id, Name, Email, Company FROM Lead WHERE Email = '\(e)' AND IsConverted = false LIMIT 10")
        let contacts = try await query("SELECT \(try await contactFields()) FROM Contact WHERE Email = '\(e)' LIMIT 10")
        return contacts.map(Self.contactRef) + leads.map(Self.leadRef)
    }

    // MARK: Contacts from emails

    /// The tour's host visits with the mail domains of their organizations (website and the addresses of the
    /// organization's contacts) and the contacts already on each visit (contact roles and the list recipient).
    public func mailScanVisits(programId: String) async throws -> [MailContacts.Visit] {
        let rows = try await query("""
            SELECT Id, Name, StageName, AccountId, Account.Name, Account.Website, \(F.recipient), \(F.recipientRel).Email \
            FROM Opportunity WHERE CampaignId = '\(Self.esc(programId))' ORDER BY \(F.visitStart) NULLS LAST, Name
            """)
        var visits = rows.map { r -> MailContacts.Visit in
            let acc = r["Account"] as? [String: Any]
            var v = MailContacts.Visit(id: r["Id"] as? String ?? "", name: r["Name"] as? String ?? "",
                                       organization: acc?["Name"] as? String ?? "", accountId: r["AccountId"] as? String,
                                       declined: (r["StageName"] as? String) == F.stageDeclined)
            v.domains.formUnion(MailContacts.domains(fromWebsite: acc?["Website"] as? String ?? ""))
            if let c = r[F.recipient] as? String { v.contactIds.insert(c) }
            if let e = (r[F.recipientRel] as? [String: Any])?["Email"] as? String { v.domains.insert(MailContacts.domain(of: e)) }
            return v
        }
        guard !visits.isEmpty else { return [] }
        let oppList = visits.map { "'\(Self.esc($0.id))'" }.joined(separator: ",")
        for r in try await query("SELECT OpportunityId, ContactId, Contact.Email FROM OpportunityContactRole WHERE OpportunityId IN (\(oppList))") {
            guard let i = visits.firstIndex(where: { $0.id == r["OpportunityId"] as? String }) else { continue }
            if let c = r["ContactId"] as? String { visits[i].contactIds.insert(c) }
            if let e = (r["Contact"] as? [String: Any])?["Email"] as? String { visits[i].domains.insert(MailContacts.domain(of: e)) }
        }
        let accounts = Set(visits.compactMap(\.accountId))
        if !accounts.isEmpty {
            let accList = accounts.sorted().map { "'\(Self.esc($0))'" }.joined(separator: ",")
            for r in try await query("SELECT AccountId, Email FROM Contact WHERE AccountId IN (\(accList)) AND Email != null LIMIT 2000") {
                guard let e = r["Email"] as? String, let acc = r["AccountId"] as? String else { continue }
                for i in visits.indices where visits[i].accountId == acc { visits[i].domains.insert(MailContacts.domain(of: e)) }
            }
        }
        for i in visits.indices {
            visits[i].domains = visits[i].domains.filter { !$0.isEmpty && !EmailRules.freemailDomains.contains($0) }
        }
        return visits
    }

    /// Contacts, leads (converted ones too — the address is taken) and active users for many addresses at once,
    /// by lower-cased address.
    public func people(emails: [String]) async throws -> [String: [SFRecordRef]] {
        var out: [String: [SFRecordRef]] = [:]
        let all = Array(Set(emails.map { $0.lowercased() })).sorted()
        let fields = try await contactFields()
        for start in stride(from: 0, to: all.count, by: 80) {
            let list = all[start..<min(start + 80, all.count)].map { "'\(Self.esc($0))'" }.joined(separator: ",")
            var refs = try await query("SELECT \(fields) FROM Contact WHERE Email IN (\(list))").map(Self.contactRef)
            refs += try await query("SELECT Id, Name, Email, Company FROM Lead WHERE Email IN (\(list))").map(Self.leadRef)
            refs += try await query("SELECT Id, Name, Email FROM User WHERE Email IN (\(list)) AND IsActive = true").map {
                SFRecordRef(kind: .user, id: $0["Id"] as? String ?? "", name: $0["Name"] as? String ?? "",
                            email: $0["Email"] as? String ?? "", accountId: nil, accountName: nil)
            }
            for r in refs { out[r.email.lowercased(), default: []].append(r) }
        }
        return out
    }

    /// Of these leads, the ones never to relate to a host visit: members of any campaign (program participants)
    /// and leads that were converted already.
    public func participantOrConvertedLeadIds(_ leadIds: [String]) async throws -> Set<String> {
        var out: Set<String> = []
        let ids = Array(Set(leadIds)).sorted()
        for start in stride(from: 0, to: ids.count, by: 150) {
            let list = ids[start..<min(start + 150, ids.count)].map { "'\(Self.esc($0))'" }.joined(separator: ",")
            for r in try await query("SELECT LeadId FROM CampaignMember WHERE LeadId IN (\(list))") {
                if let id = r["LeadId"] as? String { out.insert(id) }
            }
            for r in try await query("SELECT Id FROM Lead WHERE Id IN (\(list)) AND IsConverted = true") {
                if let id = r["Id"] as? String { out.insert(id) }
            }
        }
        return out
    }

    public func lead(_ id: String) async throws -> [String: Any] {
        guard let r = try await query("SELECT Id, FirstName, LastName, Email, Company, Title, Website, IsConverted, ConvertedContactId FROM Lead WHERE Id = '\(Self.esc(id))'").first else {
            throw AppError("The lead was not found — it may have been deleted or merged.")
        }
        return r
    }

    public func update(_ type: String, _ id: String, _ fields: [String: Any]) async throws {
        try await call("PATCH", "/sobjects/\(type)/\(id)", body: fields)
    }

    public func delete(_ type: String, _ id: String) async throws {
        try await call("DELETE", "/sobjects/\(type)/\(id)")
    }

    private var convertedStatusCache: String?
    /// The lead status that marks a lead as converted (e.g. "Qualified").
    func convertedLeadStatus() async throws -> String {
        if let s = convertedStatusCache { return s }
        guard let r = try await query("SELECT ApiName, MasterLabel FROM LeadStatus WHERE IsConverted = true ORDER BY SortOrder LIMIT 1").first,
              let s = (r["ApiName"] as? String) ?? (r["MasterLabel"] as? String) else {
            throw AppError("The database has no lead status for converted leads.")
        }
        convertedStatusCache = s
        return s
    }

    /// Converts a lead into the given account and (existing) contact, without creating an opportunity.
    /// Lead conversion exists only in the SOAP API; it is called with the same OAuth session.
    public func convertLead(_ leadId: String, accountId: String, contactId: String?, retry: Bool = true) async throws -> SalesforceSOAP.ConvertResult {
        if accessToken == nil { try await refresh() }
        let status = try await convertedLeadStatus()
        let version = settings.apiVersion.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
        guard let url = URL(string: "\(instanceURL)/services/Soap/u/\(version)") else { throw AppError("Bad Salesforce URL") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("text/xml; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\"", forHTTPHeaderField: "SOAPAction")
        req.httpBody = Data(SalesforceSOAP.convertLeadEnvelope(sessionId: accessToken ?? "", leadId: leadId, accountId: accountId,
                                                               contactId: contactId, convertedStatus: status).utf8)
        let (data, _) = try await URLSession.shared.data(for: req)
        let xml = String(data: data, encoding: .utf8) ?? ""
        let result = SalesforceSOAP.parseConvertResult(xml)
        if !result.success, retry, result.errors.contains(where: { $0.contains("INVALID_SESSION_ID") }) {
            try await refresh()
            return try await convertLead(leadId, accountId: accountId, contactId: contactId, retry: false)
        }
        return result
    }

    /// Relates a Contact to a host visit (contact role); does nothing if it is already there.
    public func addContactRole(opportunityId: String, contactId: String) async throws {
        let existing = try await count("SELECT COUNT() FROM OpportunityContactRole WHERE OpportunityId = '\(Self.esc(opportunityId))' AND ContactId = '\(Self.esc(contactId))'")
        guard existing == 0 else { return }
        _ = try await create("OpportunityContactRole", ["OpportunityId": opportunityId, "ContactId": contactId])
    }

    /// Active Salesforce users with this email (organisers — never treated as attendees or officials).
    public func findUsers(email: String) async throws -> [SFRecordRef] {
        try await query("SELECT Id, Name, Email FROM User WHERE Email = '\(Self.esc(email.lowercased()))' AND IsActive = true LIMIT 5")
            .map { SFRecordRef(kind: .user, id: $0["Id"] as? String ?? "", name: $0["Name"] as? String ?? "",
                               email: $0["Email"] as? String ?? "", accountId: nil, accountName: nil) }
    }

    /// Finds Leads/Contacts with the same first and last name (used when the email differs).
    public func findPeople(firstName: String, lastName: String) async throws -> [SFRecordRef] {
        guard !lastName.isEmpty else { return [] }
        let f = Self.esc(firstName), l = Self.esc(lastName)
        let leads = try await query("SELECT Id, Name, Email, Company FROM Lead WHERE FirstName = '\(f)' AND LastName = '\(l)' AND IsConverted = false LIMIT 10")
        let contacts = try await query("SELECT \(try await contactFields()) FROM Contact WHERE FirstName = '\(f)' AND LastName = '\(l)' LIMIT 10")
        return contacts.map(Self.contactRef) + leads.map(Self.leadRef)
    }

    public func findAccounts(name: String, domain: String?) async throws -> [SFRecordRef] {
        var conds: [String] = []
        if !name.isEmpty { conds.append("Name LIKE '%\(Self.likeEsc(name))%'") }
        if let d = domain, !d.isEmpty, !EmailRules.freemailDomains.contains(d) { conds.append("Website LIKE '%\(Self.likeEsc(d))%'") }
        guard !conds.isEmpty else { return [] }
        return try await query("SELECT Id, Name, Website FROM Account WHERE \(conds.joined(separator: " OR ")) LIMIT 10")
            .map { SFRecordRef(kind: .account, id: $0["Id"] as? String ?? "", name: $0["Name"] as? String ?? "",
                               email: "", accountId: $0["Id"] as? String, accountName: $0["Name"] as? String) }
    }

    private static func leadRef(_ r: [String: Any]) -> SFRecordRef {
        SFRecordRef(kind: .lead, id: r["Id"] as? String ?? "", name: r["Name"] as? String ?? "",
                    email: r["Email"] as? String ?? "", accountId: nil, accountName: r["Company"] as? String)
    }

    private static func contactRef(_ r: [String: Any]) -> SFRecordRef {
        SFRecordRef(kind: .contact, id: r["Id"] as? String ?? "", name: r["Name"] as? String ?? "",
                    email: r["Email"] as? String ?? "", accountId: r["AccountId"] as? String,
                    accountName: (r["Account"] as? [String: Any])?["Name"] as? String,
                    vip: r[F.vip] as? Bool ?? false, greeting: r[F.greeting] as? String)
    }

    /// Contact fields for lookups; the VIP flag only if the org has it.
    private func contactFields() async throws -> String {
        let available = try await fieldNames(of: "Contact")
        return (["Id", "Name", "Email", "AccountId", "Account.Name"] + [F.vip, F.greeting].filter(available.contains))
            .joined(separator: ", ")
    }

    public func hasContactVIP() async throws -> Bool { try await fieldNames(of: "Contact").contains(F.vip) }

    // MARK: Create

    public func create(_ type: String, _ fields: [String: Any]) async throws -> String {
        let r = try await call("POST", "/sobjects/\(type)", body: fields) as? [String: Any] ?? [:]
        guard let id = r["id"] as? String else { throw AppError("The database did not return an id for the new \(type)") }
        return id
    }

    public func addToCampaign(leadId: String, campaignId: String) async throws {
        guard !campaignId.isEmpty else { return }
        do {
            _ = try await create("CampaignMember", ["LeadId": leadId, "CampaignId": campaignId, F.memberStatus: F.newMemberStatus])
        } catch let e as APIError where e.body.contains("DUPLICATE_VALUE") || e.body.contains("already a campaign member") {
            // already a member — fine
        } catch let e as APIError where e.body.contains("Status") {
            _ = try await create("CampaignMember", ["LeadId": leadId, "CampaignId": campaignId])
        }
    }

    // MARK: Activities (emails are sent via Gmail and tracked here)

    /// Creates many completed Tasks at once (composite API, 200 per call). Returns the number created.
    @discardableResult
    public func createTasks(_ tasks: [[String: Any]]) async throws -> Int {
        var ok = 0
        for start in stride(from: 0, to: tasks.count, by: 200) {
            let records = tasks[start..<min(start + 200, tasks.count)].map { t -> [String: Any] in
                var r = t; r["attributes"] = ["type": "Task"]; return r
            }
            let resp = try await call("POST", "/composite/sobjects", body: ["allOrNone": false, "records": records]) as? [[String: Any]] ?? []
            ok += resp.filter { ($0["success"] as? Bool) == true }.count
        }
        return ok
    }

    /// Data-protection record on the member itself.
    public static func dataProtectionTask(leadId: String, fields: [ParticipantField], scope: String, date: Date = Date()) -> [String: Any] {
        ["WhoId": leadId,
         "Subject": "Data protection: passport data deleted",
         "Description": "Cleared fields: \(fields.map(\.label).joined(separator: ", ")).\nScope: \(scope).\nDeleted by the Fulbright Study Tours app.",
         "Status": F.completed, "Priority": F.priority, "ActivityDate": Dates.iso(date)]
    }

    public enum Direction: String, Sendable { case inbound = "Inbound", outbound = "Outbound" }

    /// Records an email as a completed Task (activity) on a Lead or Contact (+ Account).
    public func logEmailTask(whoId: String, whatId: String?, subject: String, body: String,
                             date: Date, direction: Direction, counterpart: String) async throws {
        var fields: [String: Any] = [
            "WhoId": whoId,
            "Subject": String("Email \(direction == .inbound ? "from" : "to") \(counterpart): \(subject)".prefix(255)),
            "Description": String(body.prefix(31000)),
            "Status": F.completed,
            "Priority": F.priority,
            "TaskSubtype": F.emailSubtype,
            "ActivityDate": Dates.iso(date),
        ]
        if let whatId, whoId.hasPrefix("003") { fields["WhatId"] = whatId }   // WhatId only allowed with Contacts
        _ = try await create("Task", fields)
    }

    // MARK: Calendar (Events)

    public func upsertEvent(_ item: AgendaItem, whatId: String?, tourName: String) async throws -> String {
        let iso = ISO8601DateFormatter()
        var fields: [String: Any] = [
            "Subject": String("\(tourName): \(item.title)".prefix(255)),
            "StartDateTime": iso.string(from: item.start),
            "EndDateTime": iso.string(from: item.end),
            "Location": String(item.location.prefix(255)),
            "Description": item.details,
        ]
        if let whatId { fields["WhatId"] = whatId }
        var existing = item.salesforceEventId
        // an event this app made for the visit already exists (lost link, other Mac) → update it instead of a duplicate
        if existing == nil, let opp = item.opportunityId {
            existing = try await query("SELECT Id FROM Event WHERE WhatId = '\(Self.esc(opp))' AND Subject LIKE '\(Self.esc(tourName)):%' ORDER BY CreatedDate LIMIT 1")
                .first?["Id"] as? String
        }
        if let id = existing {
            do {
                try await call("PATCH", "/sobjects/Event/\(id)", body: fields)
                return id
            } catch let e as APIError where e.status == 404 {
                // deleted in Salesforce → recreate
            }
        }
        return try await create("Event", fields)
    }

    public func deleteEvent(_ id: String) async throws {
        do { try await call("DELETE", "/sobjects/Event/\(id)") }
        catch let e as APIError where e.status == 404 {}
    }
}
