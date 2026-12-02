import XCTest
@testable import StudyToursCore

// MARK: - Fake Salesforce

/// 15-character fake ids with real key prefixes.
private func sfid(_ prefix: String, _ n: Int) -> String {
    let num = String(n)
    return prefix + String(repeating: "0", count: 15 - prefix.count - num.count) + num
}

private let programA = sfid("701", 1)
private let programB = sfid("701", 2)
private let childOfB = sfid("701", 3)
private let visitA = sfid("006", 1)
private let visitB = sfid("006", 2)
private let accountX = sfid("001", 1)
private let leadInB = sfid("00Q", 1)
private let leadElsewhere = sfid("00Q", 2)
private let contactOnVisitB = sfid("003", 1)
private let contactElsewhere = sfid("003", 2)
private let roleB = sfid("00K", 1)
private let memberB = sfid("00v", 1)
private let taskOnB = sfid("00T", 1)
private let taskOnA = sfid("00T", 2)

/// In-memory records with a tiny SOQL evaluator: `SELECT … FROM Obj [WHERE f = 'v' | f IN ('a','b') [AND …]] [LIMIT n]`.
private final class FakeSalesforce: SalesforceAPI, @unchecked Sendable {
    let instanceURL = "https://example.my.salesforce.com"
    private let lock = NSLock()
    var records: [String: [JSONValue]]
    private(set) var queries: [String] = []
    private(set) var created: [JSONValue] = []
    private(set) var updated: [JSONValue] = []
    private(set) var deleted: [String] = []

    init() {
        records = [
            "Campaign": [["Id": .string(programA), "Name": "2026.09 Brussels Study Tour", "ParentId": nil],
                         ["Id": .string(programB), "Name": "2027.09 Brussels Study Tour", "ParentId": nil],
                         ["Id": .string(childOfB), "Name": "Thank-you letters 2027", "ParentId": .string(programB)]],
            "Opportunity": [["Id": .string(visitA), "Name": "Example Ministry 2026", "CampaignId": .string(programA), "StageName": "Closed Won", "AccountId": .string(accountX)],
                            ["Id": .string(visitB), "Name": "Example Ministry 2027", "CampaignId": .string(programB), "StageName": "Qualification", "AccountId": .string(accountX)]],
            "Account": [["Id": .string(accountX), "Name": "Example Ministry"]],
            "Lead": [["Id": .string(leadInB), "FirstName": "Jane", "LastName": "Doe", "Identification_Number__c": "X1234567",
                      "Birth_Date__c": "1990-01-01"],
                     ["Id": .string(leadElsewhere), "FirstName": "John", "LastName": "Doe"]],
            "Contact": [["Id": .string(contactOnVisitB), "LastName": "Example"], ["Id": .string(contactElsewhere), "LastName": "Other"]],
            "CampaignMember": [["Id": .string(memberB), "CampaignId": .string(programB), "LeadId": .string(leadInB), "ContactId": nil]],
            "OpportunityContactRole": [["Id": .string(roleB), "OpportunityId": .string(visitB), "ContactId": .string(contactOnVisitB),
                                        "Opportunity": ["CampaignId": .string(programB)]]],
            "Task": [["Id": .string(taskOnB), "Subject": "Book the bus", "WhatId": .string(programB), "WhoId": nil],
                     ["Id": .string(taskOnA), "Subject": "Old task", "WhatId": .string(visitA), "WhoId": nil]],
        ]
    }

    /// Salesforce matches 18-character ids to their 15-character form.
    private static func norm(_ s: String) -> String { s.count == 18 ? String(s.prefix(15)) : s }

    private static func value(_ r: JSONValue, _ path: String) -> JSONValue? {
        path.split(separator: ".").reduce(Optional(r)) { cur, k in cur?[String(k)] }
    }

    func queryPage(_ soql: String) async throws -> JSONValue {
        lock.withLock { queries.append(soql) }
        let s = soql.trimmingCharacters(in: .whitespaces)
        guard let fromR = s.range(of: #"(?i)\bFROM\s+(\w+)"#, options: .regularExpression) else { throw AppError("bad soql") }
        let object = String(s[fromR].split(separator: " ").last!)
        var rows = lock.withLock { records[object] ?? [] }
        if let whereR = s.range(of: #"(?i)\bWHERE\s+(.+?)(\s+LIMIT\s+\d+)?$"#, options: .regularExpression) {
            var clause = String(s[whereR].dropFirst(6))
            if let l = clause.range(of: #"(?i)\s+LIMIT\s+\d+$"#, options: .regularExpression) { clause.removeSubrange(l) }
            for cond in clause.components(separatedBy: " AND ") {
                let c = cond.trimmingCharacters(in: .whitespaces)
                if let r = c.range(of: #"^([\w.]+)\s+IN\s+\((.*)\)$"#, options: .regularExpression), r.lowerBound == c.startIndex {
                    let field = String(c.split(separator: " ")[0])
                    let inner = c[c.index(after: c.firstIndex(of: "(")!)..<c.lastIndex(of: ")")!]
                    let vals = Set(inner.split(separator: ",").map { Self.norm($0.trimmingCharacters(in: CharacterSet(charactersIn: "' "))) })
                    rows = rows.filter { Self.value($0, field)?.string.map { vals.contains(Self.norm($0)) } ?? false }
                } else if let eq = c.range(of: " = ") {
                    let field = String(c[..<eq.lowerBound])
                    let val = c[eq.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                    rows = rows.filter { Self.value($0, field)?.string.map(Self.norm) == Self.norm(val) }
                } else if let ne = c.range(of: " != ") {
                    let field = String(c[..<ne.lowerBound])
                    rows = rows.filter { Self.value($0, field) != nil && Self.value($0, field) != .null }
                }
            }
        }
        if s.lowercased().hasPrefix("select count()") {
            return ["totalSize": .number(Double(rows.count)), "done": true, "records": []]
        }
        let withAttributes = rows.map { r -> JSONValue in
            var o = r.object ?? [:]; o["attributes"] = ["type": .string(object), "url": "/x"]; return .object(o)
        }
        return ["totalSize": .number(Double(rows.count)), "done": true, "records": .array(withAttributes)]
    }

    func describeObject(_ name: String) async throws -> JSONValue {
        func f(_ n: String, _ type: String = "string", create: Bool = true, update: Bool = true, nameField: Bool = false,
               picklist: [String] = []) -> JSONValue {
            ["name": .string(n), "label": .string(n), "type": .string(type), "createable": .bool(create), "updateable": .bool(update),
             "nillable": true, "nameField": .bool(nameField),
             "picklistValues": .array(picklist.map { ["value": .string($0), "active": true] })]
        }
        switch name {
        case "Opportunity":
            return ["label": "Opportunity", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("Name", nameField: true),
                f("StageName", "picklist", picklist: ["Qualification", "Closed Won", "Closed Lost"]),
                f("CampaignId", "reference"), f("AccountId", "reference"), f("CloseDate", "date"),
                f("Probability", "percent", create: false, update: false)]]
        case "Lead":
            return ["label": "Member", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("FirstName"), f("LastName", nameField: true),
                f("Identification_Number__c"), f("Birth_Date__c", "date"), f("Dietary_Needs__c")]]
        case "Task":
            return ["label": "Task", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("Subject", nameField: true), f("WhatId", "reference"), f("WhoId", "reference")]]
        case "Account":
            return ["label": "Account", "deletable": true, "fields": [f("Id", "id", create: false, update: false), f("Name", nameField: true)]]
        default:
            return ["label": .string(name), "deletable": true, "fields": [f("Id", "id", create: false, update: false), f("Name", nameField: true)]]
        }
    }

    func describeGlobal() async throws -> JSONValue {
        ["sobjects": [["name": "Opportunity", "label": "Opportunity", "queryable": true],
                      ["name": "OpportunityHistory", "label": "History", "queryable": true],
                      ["name": "Lead", "label": "Member", "queryable": true],
                      ["name": "SetupThing", "label": "Setup", "queryable": false]]]
    }

    func compositeCreate(_ records: [JSONValue]) async throws -> [JSONValue] {
        lock.withLock { created += records }
        return records.enumerated().map { i, _ in ["id": .string(sfid("006", 100 + i)), "success": true, "errors": []] }
    }
    func compositeUpdate(_ records: [JSONValue]) async throws -> [JSONValue] {
        lock.withLock { updated += records }
        return records.map { ["id": $0["Id"] ?? .null, "success": true, "errors": []] }
    }
    func compositeDelete(_ ids: [String]) async throws -> [JSONValue] {
        lock.withLock { deleted += ids }
        return ids.map { _ in ["success": false, "errors": [["message": "ENTITY_IS_DELETED"]]] }
    }
}

private let scopeB = ProgramScope(programId: programB, programName: "2027.09 Brussels Study Tour")

private func integration(_ fake: FakeSalesforce, connected: Bool = true) -> SalesforceIntegration {
    SalesforceIntegration(api: fake, isConnected: { connected })
}

private func tool(_ i: SalesforceIntegration, _ name: String) -> AssistantTool { i.tools.first { $0.spec.name == name }! }

// MARK: - Guard

final class SalesforceGuardTests: XCTestCase {
    func testBlockedFieldsComeFromTheMapping() {
        let b = SalesforceGuard.blockedFields
        for f in ["identification_number__c", "birth_date__c", "citizenship__c", "expiry_date__c", "issuing_country__c",
                  "identification_type__c", "emergency_contact_name__c", "emergency_contact_phone__c"] {
            XCTAssertTrue(b.contains(f), f)
        }
        XCTAssertFalse(b.contains("dietary_needs__c"))
        XCTAssertFalse(b.contains("email"))
    }

    func testQueriesNamingBlockedFieldsAreRefused() {
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "SELECT Id, Identification_Number__c FROM Lead"))
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "select id from lead where birth_date__c < 2000-01-01"))
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "SELECT Lead.Citizenship__c FROM CampaignMember"))
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "SELECT COUNT(Emergency_Contact_Phone__c) FROM Lead"))
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "SELECT FIELDS(ALL) FROM Lead LIMIT 200"))
        XCTAssertNotNil(SalesforceGuard.refusal(soql: "SELECT FIELDS( custom ) FROM Lead LIMIT 200"))
        XCTAssertNil(SalesforceGuard.refusal(soql: "SELECT FIELDS(STANDARD) FROM Lead LIMIT 200"))
        XCTAssertNil(SalesforceGuard.refusal(soql: "SELECT Id, FirstName, Dietary_Needs__c FROM Lead"))
    }

    func testStripRemovesBlockedFieldsAtAnyDepth() {
        let v: JSONValue = ["Id": "1", "Identification_Number__c": "X", "Lead": ["BIRTH_DATE__C": "1990", "FirstName": "Jane"],
                            "list": [["Citizenship__c": "DE", "a": 1]]]
        XCTAssertEqual(SalesforceGuard.strip(v), ["Id": "1", "Lead": ["FirstName": "Jane"], "list": [["a": 1]]])
    }

    func testLimitIsAddedWhereMissing() {
        XCTAssertEqual(SalesforceIntegration.withLimit("SELECT Id FROM Lead;"), "SELECT Id FROM Lead LIMIT 200")
        XCTAssertEqual(SalesforceIntegration.withLimit("SELECT Id FROM Lead LIMIT 5"), "SELECT Id FROM Lead LIMIT 5")
        XCTAssertEqual(SalesforceIntegration.withLimit("SELECT Id FROM Lead limit 5 offset 10"), "SELECT Id FROM Lead limit 5 offset 10")
        XCTAssertEqual(SalesforceIntegration.withLimit("SELECT COUNT() FROM Lead"), "SELECT COUNT() FROM Lead")
        XCTAssertEqual(SalesforceIntegration.withLimit("SELECT Id, (SELECT Id FROM Contacts LIMIT 5) FROM Account"),
                       "SELECT Id, (SELECT Id FROM Contacts LIMIT 5) FROM Account LIMIT 200")
    }

    func testToolDefinitionsAreValid() {
        XCTAssertEqual(ToolRegistry([integration(FakeSalesforce())]).validationErrors(), [])
    }

    func testSystemNotesUseTheMapping() {
        let n = integration(FakeSalesforce()).systemNotes
        XCTAssertTrue(n.contains("host visit = Opportunity"))
        XCTAssertTrue(n.contains("Closed Won"))
        XCTAssertTrue(n.contains("Visit_Start__c"))
        XCTAssertFalse(n.contains("Identification_Number__c"))
    }
}

// MARK: - Read tools

final class SalesforceReadToolTests: XCTestCase {
    func testQueryReturnsCleanRecordsWithoutBlockedFields() async throws {
        let fake = FakeSalesforce()
        let out = try await tool(integration(fake), "salesforce_query").run(["soql": .string("SELECT Id, FirstName FROM Lead WHERE Id = '\(leadInB)'")], nil)
        let rec = out.content["records"]?.array?.first
        XCTAssertEqual(rec?["FirstName"], "Jane")
        XCTAssertNil(rec?["attributes"])
        XCTAssertNil(rec?["Identification_Number__c"], "stripped even if Salesforce returned it")
        XCTAssertNil(rec?["Birth_Date__c"])
        XCTAssertEqual(out.summary, "Queried Lead — 1 record")
        XCTAssertEqual(out.links.first?.url, "https://example.my.salesforce.com/\(leadInB)")
        XCTAssertTrue(fake.queries.last?.hasSuffix("LIMIT 200") ?? false)
    }

    func testBlockedQueryNeverReachesSalesforce() async {
        let fake = FakeSalesforce()
        do {
            _ = try await tool(integration(fake), "salesforce_query").run(["soql": "SELECT Identification_Number__c FROM Lead"], nil)
            XCTFail("expected refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("passport"))
        }
        XCTAssertTrue(fake.queries.isEmpty)
    }

    func testOnlySelectQueries() async {
        do {
            _ = try await tool(integration(FakeSalesforce()), "salesforce_query").run(["soql": "DELETE FROM Lead"], nil)
            XCTFail("expected refusal")
        } catch {}
    }

    func testCountQuery() async throws {
        let out = try await tool(integration(FakeSalesforce()), "salesforce_query")
            .run(["soql": .string("SELECT COUNT() FROM Opportunity WHERE CampaignId = '\(programB)'")], nil)
        XCTAssertEqual(out.content["totalSize"], 1)
        XCTAssertEqual(out.summary, "Counted Opportunity — 1")
    }

    func testDescribeHidesBlockedFieldsAndListsObjects() async throws {
        let i = integration(FakeSalesforce())
        let lead = try await tool(i, "salesforce_describe").run(["object": "Lead"], nil)
        let names = lead.content["fields"]?.array?.compactMap { $0["name"]?.string } ?? []
        XCTAssertEqual(names, ["Id", "FirstName", "LastName", "Dietary_Needs__c"])
        let opp = try await tool(i, "salesforce_describe").run(["object": "Opportunity"], nil)
        let stage = opp.content["fields"]?.array?.first { $0["name"] == "StageName" }
        XCTAssertEqual(stage?["picklistValues"], ["Qualification", "Closed Won", "Closed Lost"])
        let all = try await tool(i, "salesforce_describe").run([:], nil)
        XCTAssertEqual(all.content["objects"]?.array?.compactMap { $0["name"]?.string }, ["Opportunity", "Lead"])
    }
}

// MARK: - Write tools and scope

final class SalesforceWriteToolTests: XCTestCase {

    func testUpdatePlanShowsOldAndNewValues() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_update").plan!(
            ["object": "Opportunity", "updates": [["id": .string(visitB), "fields": ["StageName": "Closed Won"]]]])
        XCTAssertEqual(plan.title, "May I proceed to update 1 Opportunity record?")
        XCTAssertEqual(plan.rows, [ChangeRow(object: "Opportunity", record: "Example Ministry 2027", field: "StageName",
                                             old: "Qualification", new: "Closed Won")])
        XCTAssertEqual(plan.targets, [.existing(system: "salesforce", object: "Opportunity", id: visitB)])
    }

    func testUpdateRejectsUnknownReadOnlyAndBlockedFields() async {
        let i = integration(FakeSalesforce())
        func reason(_ object: String, _ id: String, _ fields: JSONValue) async -> String {
            do { _ = try await tool(i, "salesforce_update").plan!(["object": .string(object), "updates": [["id": .string(id), "fields": fields]]]); return "" }
            catch { return error.localizedDescription }
        }
        let unknown = await reason("Opportunity", visitB, ["Stage": "x"])
        XCTAssertTrue(unknown.contains("no field(s) Stage"))
        let readOnly = await reason("Opportunity", visitB, ["Probability": 50])
        XCTAssertTrue(readOnly.contains("cannot be set: Probability"))
        let blocked = await reason("Lead", leadInB, ["Identification_Number__c": "Y"])
        XCTAssertTrue(blocked.contains("Passport"))
        let missing = await reason("Opportunity", sfid("006", 99), ["StageName": "x"])
        XCTAssertTrue(missing.contains("was not found"))
    }

    func testCreateRunsExactlyTheApprovedPayload() async throws {
        let fake = FakeSalesforce()
        let t = tool(integration(fake), "salesforce_create")
        let plan = try await t.plan!(["object": "Opportunity",
                                      "records": [["Name": "Example Agency 2027", "CampaignId": .string(programB), "StageName": "Qualification"]]])
        XCTAssertEqual(plan.targets, [.new(system: "salesforce", object: "Opportunity",
                                           fields: ["Name": "Example Agency 2027", "CampaignId": .string(programB), "StageName": "Qualification"])])
        // run ignores different arguments and uses the plan
        let out = try await t.run(["object": "Account", "records": [["Name": "Other"]]], plan)
        XCTAssertEqual(fake.created.first?["attributes"]?["type"], "Opportunity")
        XCTAssertEqual(fake.created.first?["Name"], "Example Agency 2027")
        XCTAssertEqual(out.summary, "Created 1 Opportunity record")
    }

    func testDeleteReportsFailuresAndWarns() async throws {
        let fake = FakeSalesforce()
        let t = tool(integration(fake), "salesforce_delete")
        let plan = try await t.plan!(["object": "Task", "ids": [.string(taskOnB)]])
        XCTAssertEqual(plan.rows.first?.record, "Book the bus")
        XCTAssertTrue(plan.warnings.first?.contains("recycle bin") ?? false)
        let out = try await t.run([:], plan)
        XCTAssertEqual(fake.deleted, [taskOnB])
        XCTAssertEqual(out.summary, "Deleted 0 Task records, 1 failed")
        XCTAssertEqual(out.content["failed"]?.array?.first?["error"], "ENTITY_IS_DELETED")
    }

    // Scope rules (program B selected)

    private func violations(_ targets: [RecordTarget]) async throws -> [String] {
        try await integration(FakeSalesforce()).scopeViolations(targets, in: scopeB)
    }
    private func existing(_ object: String, _ id: String) -> RecordTarget { .existing(system: "salesforce", object: object, id: id) }
    private func new(_ object: String, _ fields: JSONValue) -> RecordTarget { .new(system: "salesforce", object: object, fields: fields) }

    func testExistingRecordsOfTheProgramAreInScope() async throws {
        let ok = try await violations([existing("Campaign", programB), existing("Campaign", childOfB),
                                       existing("Opportunity", visitB), existing("OpportunityContactRole", roleB),
                                       existing("CampaignMember", memberB), existing("Lead", leadInB),
                                       existing("Contact", contactOnVisitB), existing("Task", taskOnB)])
        XCTAssertEqual(ok, [])
    }

    func testRecordsOfOtherProgramsAndSharedRecordsAreReadOnly() async throws {
        let v = try await violations([existing("Campaign", programA), existing("Opportunity", visitA),
                                      existing("Lead", leadElsewhere), existing("Contact", contactElsewhere),
                                      existing("Task", taskOnA), existing("Account", accountX)])
        XCTAssertEqual(v.count, 6)
        XCTAssertTrue(v.contains("Account \(accountX) does not belong to the selected program"))
    }

    func testIdsMayBe18Characters() async throws {
        let v = try await violations([existing("Opportunity", visitB + "AAA")])
        XCTAssertEqual(v, [])
    }

    func testNewRecordsMustBeTiedToTheProgram() async throws {
        let ok = try await violations([new("Opportunity", ["CampaignId": .string(programB)]),
                                       new("CampaignMember", ["CampaignId": .string(programB), "LeadId": .string(leadElsewhere)]),
                                       new("Campaign", ["ParentId": .string(programB)]),
                                       new("OpportunityContactRole", ["OpportunityId": .string(visitB), "ContactId": .string(contactElsewhere)]),
                                       new("Task", ["WhatId": .string(visitB)])])
        XCTAssertEqual(ok, [])
        let blocked = try await violations([new("Opportunity", ["CampaignId": .string(programA)]),
                                            new("Opportunity", ["Name": "No program"]),
                                            new("OpportunityContactRole", ["OpportunityId": .string(visitA)]),
                                            new("Task", ["WhatId": .string(programB), "WhoId": .string(leadElsewhere)]),
                                            new("Task", ["Subject": "unlinked"]),
                                            new("Lead", ["LastName": "Doe"]),
                                            new("Account", ["Name": "Example"])])
        XCTAssertEqual(blocked.count, 7)
        XCTAssertTrue(blocked.contains("new Lead records cannot be created by Bill yet"))
    }

    func testMovingAVisitToAnotherProgramIsBlocked() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_update").plan!(
            ["object": "Opportunity", "updates": [["id": .string(visitB), "fields": ["CampaignId": .string(programA)]]]])
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, ["new Opportunity must have CampaignId = the selected program"])
    }

    func testInvalidIdsNeverReachSOQL() async throws {
        let fake = FakeSalesforce()
        let v = try await integration(fake).scopeViolations([existing("Opportunity", "006' OR Id != '")], in: scopeB)
        XCTAssertEqual(v.count, 1)
        XCTAssertTrue(fake.queries.isEmpty)
    }

    // Whole flow through the engine

    func testCopyFromProgramAIntoSelectedProgramB() async throws {
        let fake = FakeSalesforce()
        let p = ScriptedChat([
            ChatTurn(parts: [.toolCall(id: "1", name: "salesforce_query",
                                       arguments: ["soql": .string("SELECT Id, Name, AccountId FROM Opportunity WHERE CampaignId = '\(programA)'")])], stop: .toolCalls),
            ChatTurn(parts: [.toolCall(id: "2", name: "salesforce_create",
                                       arguments: ["object": "Opportunity", "records": [["Name": "Example Ministry 2027 (copy)", "CampaignId": .string(programB),
                                                                                         "AccountId": .string(accountX), "StageName": "Qualification"]]])], stop: .toolCalls),
            ChatTurn(parts: [.toolCall(id: "3", name: "salesforce_update",
                                       arguments: ["object": "Opportunity", "updates": [["id": .string(visitA), "fields": ["StageName": "Closed Lost"]]]])], stop: .toolCalls),
            ChatTurn(parts: [.text("Done, with one exception.")], stop: .done),
        ])
        let approvals = Box()
        let e = ChatEngine(provider: p, registry: ToolRegistry([integration(fake)]), scope: scopeB,
                           approve: { _, _ in approvals.increment(); return .approved })
        let out = await e.respond(system: "", history: [.user("Copy last year's visits.")])
        XCTAssertEqual(out.end, .completed)
        func result(_ m: Int) -> (String, Bool) {
            guard case let .toolResult(_, c, err)? = out.messages[m].parts.first else { return ("", false) }
            return (c, err)
        }
        XCTAssertFalse(result(1).1, "reading program A is allowed")
        XCTAssertFalse(result(3).1, "creating in program B is allowed")
        XCTAssertTrue(result(5).1, "changing program A is blocked")
        XCTAssertTrue(result(5).0.contains("outside_selected_program"))
        XCTAssertEqual(approvals.value, 1, "only the allowed change was put to the user")
        XCTAssertEqual(fake.created.count, 1)
        XCTAssertTrue(fake.updated.isEmpty)
    }
}

private final class ScriptedChat: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [ChatTurn]
    init(_ s: [ChatTurn]) { script = s }
    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        lock.withLock { script.isEmpty ? ChatTurn(parts: [.text("…")], stop: .done) : script.removeFirst() }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
