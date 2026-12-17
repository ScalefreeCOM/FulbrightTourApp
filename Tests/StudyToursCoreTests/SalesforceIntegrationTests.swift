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
private let leadInB2 = sfid("00Q", 3)
private let memberB2 = sfid("00v", 2)
private let accountUni = sfid("001", 3)
private let roleB = sfid("00K", 1)
private let memberB = sfid("00v", 1)
private let taskOnB = sfid("00T", 1)
private let taskOnA = sfid("00T", 2)
private let auditOnB = sfid("00T", 3)
private let memberA = sfid("00v", 3)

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
            "Account": [["Id": .string(accountX), "Name": "Example Ministry"], ["Id": .string(accountUni), "Name": "Example University"]],
            "Lead": [["Id": .string(leadInB), "FirstName": "Jane", "LastName": "Doe", "Identification_Number__c": "X1234567",
                      "Birth_Date__c": "1990-01-01"],
                     ["Id": .string(leadElsewhere), "FirstName": "John", "LastName": "Doe", "Greeting__c": "Dear John:", "IsConverted": false],
                     ["Id": .string(leadInB2), "FirstName": "Jane", "LastName": "Roe", "Name": "Jane Roe", "Company": "Example University",
                      "Greeting__c": "Dear Ms Roe:", "IsConverted": false]],
            "Contact": [["Id": .string(contactOnVisitB), "LastName": "Example", "Name": "Alex Example", "AccountId": .string(accountX),
                         "Account": ["Name": "Example Ministry"]], ["Id": .string(contactElsewhere), "LastName": "Other"]],
            "CampaignMember": [["Id": .string(memberB), "CampaignId": .string(programB), "LeadId": .string(leadInB), "ContactId": nil,
                                "Campaign": ["Name": "2027.09 Brussels Study Tour"], "Lead": ["FirstName": "Jane", "LastName": "Doe"]],
                               ["Id": .string(memberA), "CampaignId": .string(programA), "LeadId": .string(leadElsewhere), "ContactId": nil],
                               ["Id": .string(memberB2), "CampaignId": .string(programB), "LeadId": .string(leadInB2), "ContactId": nil]],
            "OpportunityContactRole": [["Id": .string(roleB), "OpportunityId": .string(visitB), "ContactId": .string(contactOnVisitB), "Role": "Official",
                                        "Opportunity": ["CampaignId": .string(programB), "Name": "Example Ministry 2027"],
                                        "Contact": ["FirstName": "Alex", "LastName": "Example"]]],
            "Task": [["Id": .string(taskOnB), "Subject": "Book the bus", "WhatId": .string(programB), "WhoId": nil],
                     ["Id": .string(taskOnA), "Subject": "Old task", "WhatId": .string(visitA), "WhoId": nil],
                     ["Id": .string(auditOnB), "Subject": "Bill · Prompt: Which visits?", "WhatId": .string(programB), "WhoId": nil]],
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
            if let o = clause.range(of: #"(?i)\s+ORDER\s+BY\s+.*$"#, options: .regularExpression) { clause.removeSubrange(o) }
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
               picklist: [String] = [], required: Bool = false) -> JSONValue {
            ["name": .string(n), "label": .string(n), "type": .string(type), "createable": .bool(create), "updateable": .bool(update),
             "nillable": .bool(!required), "nameField": .bool(nameField),
             "picklistValues": .array(picklist.map { ["value": .string($0), "active": true] })]
        }
        switch name {
        case "Opportunity":
            return ["label": "Opportunity", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("Name", nameField: true),
                f("StageName", "picklist", picklist: ["Qualification", "Closed Won", "Closed Lost"]),
                f("CampaignId", "reference"), f("AccountId", "reference"), f("CloseDate", "date"),
                f("Description", "textarea"), f("Budget_Confirmed__c", "boolean"),
                f("Probability", "percent", create: false, update: false)]]
        case "Lead":
            return ["label": "Member", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("FirstName"), f("LastName", nameField: true),
                f("Identification_Number__c"), f("Birth_Date__c", "date"), f("Dietary_Needs__c"),
                f("Company"), f("Greeting__c"), f("IsConverted", "boolean", create: false, update: false)]]
        case "Task":
            return ["label": "Task", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("Subject", nameField: true), f("WhatId", "reference"), f("WhoId", "reference")]]
        case "Contact":
            return ["label": "Contact", "deletable": true, "fields": [
                f("Id", "id", create: false, update: false), f("FirstName"), f("LastName", nameField: true, required: true),
                f("Greeting__c", required: true), f("Title"), f("AccountId", "reference")]]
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
        let base = lock.withLock { let b = created.count; created += records; return b }
        return records.enumerated().map { i, r in
            let prefix = r["attributes"]?["type"] == "OpportunityContactRole" ? "00K" : "006"
            return ["id": .string(sfid(prefix, 100 + base + i)), "success": true, "errors": []]
        }
    }
    func compositeUpdate(_ records: [JSONValue]) async throws -> [JSONValue] {
        lock.withLock { updated += records }
        return records.map { ["id": $0["Id"] ?? .null, "success": true, "errors": []] }
    }
    private(set) var conversions: [(lead: String, account: String?, contact: String?)] = []
    func convertLead(_ leadId: String, accountId: String?, contactId: String?) async throws -> SalesforceSOAP.ConvertResult {
        lock.withLock { conversions.append((leadId, accountId, contactId)) }
        return .init(success: true, contactId: contactId ?? sfid("003", 200), accountId: accountId ?? sfid("001", 200), errors: [])
    }
    func compositeDelete(_ ids: [String]) async throws -> [JSONValue] {
        lock.withLock { deleted += ids }
        return ids.map { ["id": .string($0), "success": true, "errors": []] }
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
        XCTAssertEqual(names, ["Id", "FirstName", "LastName", "Dietary_Needs__c", "Company", "Greeting__c", "IsConverted"])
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
        let plan = try await tool(i, "salesforce_update").makePlan(
            ["object": "Opportunity", "updates": [["id": .string(visitB), "fields": ["StageName": "Closed Won"]]]])
        XCTAssertEqual(plan.title, "May I proceed to update 1 Opportunity record?")
        XCTAssertEqual(plan.rows, [ChangeRow(object: "Opportunity", record: "Example Ministry 2027", field: "StageName",
                                             old: "Qualification", new: "Closed Won")])
        XCTAssertEqual(plan.targets, [.existing(system: "salesforce", object: "Opportunity", id: visitB)])
    }

    func testUpdateRejectsUnknownReadOnlyAndBlockedFields() async {
        let i = integration(FakeSalesforce())
        func reason(_ object: String, _ id: String, _ fields: JSONValue) async -> String {
            do { _ = try await tool(i, "salesforce_update").makePlan(["object": .string(object), "updates": [["id": .string(id), "fields": fields]]]); return "" }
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
        let plan = try await t.makePlan(["object": "Opportunity",
                                      "records": [["Name": "Example Agency 2027", "CampaignId": .string(programB), "StageName": "Qualification"]]])
        XCTAssertEqual(plan.targets, [.new(system: "salesforce", object: "Opportunity",
                                           fields: ["Name": "Example Agency 2027", "CampaignId": .string(programB), "StageName": "Qualification"])])
        // run ignores different arguments and uses the plan
        let out = try await t.run(["object": "Account", "records": [["Name": "Other"]]], plan)
        XCTAssertEqual(fake.created.first?["attributes"]?["type"], "Opportunity")
        XCTAssertEqual(fake.created.first?["Name"], "Example Agency 2027")
        XCTAssertEqual(out.summary, "Created 1 Opportunity record")
    }

    func testMissingRequiredFieldsAreReportedBeforeTheCard() async throws {
        let t = tool(integration(FakeSalesforce()), "salesforce_create")
        do {
            _ = try await t.makePlan(["object": "Contact", "records": [["LastName": "Doe", "Title": "Head of Unit"],
                                                                      ["LastName": "Roe", "Greeting__c": "Dear Ms Roe:"]]])
            XCTFail("expected missing required field")
        } catch {
            XCTAssertTrue("\(error.localizedDescription)".contains("Greeting__c (Greeting__c) in 1 of 2 records"), "\(error)")
        }
        let ok = try await t.makePlan(["object": "Contact", "records": [["LastName": "Doe", "Greeting__c": "Dear Dr. Doe:"]]])
        XCTAssertEqual(ok.rows.count, 2)
    }

    func testFailureReasonsReachTheSummary() {
        let out = SalesforceIntegration.output(
            [["success": false, "errors": [["statusCode": "REQUIRED_FIELD_MISSING", "message": "Required fields are missing", "fields": ["Greeting__c"]]]]],
            verb: "Created", object: "Contact", api: FakeSalesforce())
        XCTAssertEqual(out.summary, "Created 0 Contact records, 1 failed (REQUIRED_FIELD_MISSING: Required fields are missing [Greeting__c])")
    }

    // Lead conversion

    func testConvertingNeedsTheGreetingOnTheLead() async throws {
        let t = tool(integration(FakeSalesforce()), "salesforce_convert_lead")
        do {
            _ = try await t.makePlan(["leads": [["leadId": .string(leadInB)]]])
            XCTFail("expected missing greeting")
        } catch {
            XCTAssertTrue("\(error.localizedDescription)".contains("Greeting__c"), "\(error)")
            XCTAssertTrue("\(error.localizedDescription)".contains("leadFields"), "\(error)")
        }
    }

    func testConvertIntoTheExistingAccountOfTheCompany() async throws {
        let fake = FakeSalesforce()
        let i = integration(fake)
        let t = tool(i, "salesforce_convert_lead")
        let plan = try await t.makePlan(["leads": [["leadId": .string(leadInB2)]]])
        XCTAssertEqual(plan.title, "May I proceed to convert 1 member into contact?")
        XCTAssertTrue(plan.rows.contains { $0.field == "Account" && $0.new == "Example University (existing)" })
        XCTAssertTrue(plan.warnings.contains { $0.contains("cannot be undone") })
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, [])
        let out = try await t.run([:], plan)
        XCTAssertEqual(fake.conversions.first?.lead, leadInB2)
        XCTAssertEqual(fake.conversions.first?.account, accountUni)
        XCTAssertNil(fake.conversions.first?.contact)
        XCTAssertEqual(out.summary, "Converted 1 Lead into Contacts")
        XCTAssertEqual(out.links.count, 1)
    }

    func testMergeIntoAnExistingContactUsesItsAccount() async throws {
        let fake = FakeSalesforce()
        let i = integration(fake)
        let plan = try await tool(i, "salesforce_convert_lead").makePlan(["leads": [["leadId": .string(leadInB), "contactId": .string(contactOnVisitB)]]])
        XCTAssertTrue(plan.rows.contains { $0.new == "merged into existing Contact Alex Example" })
        XCTAssertTrue(plan.rows.contains { $0.field == "Account" && $0.new == "Example Ministry" })
        _ = try await tool(i, "salesforce_convert_lead").run([:], plan)
        XCTAssertEqual(fake.conversions.first?.account, accountX)
        XCTAssertEqual(fake.conversions.first?.contact, contactOnVisitB)
    }

    func testLeadsOutsideTheProgramCanBeConverted() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_convert_lead").makePlan(
            ["leads": [["leadId": .string(leadElsewhere), "accountId": .string(accountX)],
                       ["leadId": .string(leadInB2), "contactId": .string(contactOnVisitB)]]])
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, [])
    }

    func testAMissingGreetingIsSetOnTheLeadBeforeConverting() async throws {
        let fake = FakeSalesforce()
        let t = tool(integration(fake), "salesforce_convert_lead")
        let plan = try await t.makePlan(["leads": [["leadId": .string(leadInB), "leadFields": ["Greeting__c": "Dear Ms Doe:"]]]])
        XCTAssertTrue(plan.rows.contains { $0.field == "Greeting__c" && $0.new == "Dear Ms Doe:" })
        _ = try await t.run([:], plan)
        XCTAssertEqual(fake.updated.first?["Greeting__c"], "Dear Ms Doe:")
        XCTAssertEqual(fake.updated.first?["Id"]?.string, leadInB)
        XCTAssertEqual(fake.conversions.first?.lead, leadInB)
        // leadFields cannot be used to change anything else of the Lead
        do {
            _ = try await t.makePlan(["leads": [["leadId": .string(leadInB), "leadFields": ["Greeting__c": "Dear Ms Doe:", "Email": "x@example.com"]]]])
            XCTFail("expected refusal")
        } catch { XCTAssertTrue("\(error.localizedDescription)".contains("not Email"), "\(error)") }
    }

    func testTheCardShowsNamesInsteadOfIds() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_create").makePlan(
            ["object": "Task", "records": [["Subject": "Call", "WhatId": .string(programB), "WhoId": .string(leadInB)]]])
        let values = plan.rows.compactMap(\.new)
        XCTAssertTrue(values.contains("2027.09 Brussels Study Tour"), "\(values)")
        XCTAssertTrue(values.contains("Jane Doe"), "\(values)")
        XCTAssertFalse(values.contains(programB))
        // the payload keeps the ids
        XCTAssertEqual(plan.payload["records"]?.array?.first?["WhatId"]?.string, programB)

        let update = try await tool(i, "salesforce_update").makePlan(
            ["object": "Opportunity", "updates": [["id": .string(visitB), "fields": ["AccountId": .string(accountUni)]]]])
        let row = try XCTUnwrap(update.rows.first { $0.field == "AccountId" })
        XCTAssertEqual(row.old, "Example Ministry")
        XCTAssertEqual(row.new, "Example University")
        XCTAssertEqual(row.record, "Example Ministry 2027")
    }

    func testLinksShowNamesInsteadOfIds() async {
        let links = await SalesforceIntegration.namingLinks(
            [ToolLink(title: "Opportunity \(visitB)", url: "https://example.my.salesforce.com/\(visitB)"),
             ToolLink(title: "Contact \(leadInB)", url: "https://example.my.salesforce.com/\(leadInB)"),
             ToolLink(title: "Drive folder", url: "https://drive.example.com/x")],
            api: FakeSalesforce())
        XCTAssertEqual(links.map(\.title), ["Example Ministry 2027", "Jane Doe", "Drive folder"])
    }

    func testErrorsAndScopeReasonsShowNamesInsteadOfIds() async throws {
        let i = integration(FakeSalesforce())
        let missing = sfid("006", 99)
        do {
            _ = try await tool(i, "salesforce_update").makePlan(
                ["object": "Opportunity", "updates": [["id": .string(missing), "fields": ["Name": "X"]]]])
            XCTFail("expected an error")
        } catch {
            let m = error.localizedDescription
            XCTAssertFalse(m.contains(missing), m)
            XCTAssertTrue(m.contains("a host visit"), m)
        }
        let v = try await i.scopeViolations([.existing(system: "salesforce", object: "Lead", id: leadElsewhere)], in: scopeB)
        XCTAssertEqual(v.count, 1)
        XCTAssertFalse(v[0].contains(leadElsewhere), v[0])
        XCTAssertEqual(RecordIdText.scrub("Program 701000000000001AAA not found"), "Program a program not found")
        XCTAssertEqual(RecordIdText.scrub("Room 0012 at 10:00"), "Room 0012 at 10:00")
    }

    func testBillHasNoDeleteTool() {
        let names = integration(FakeSalesforce()).tools.map(\.spec.name)
        XCTAssertFalse(names.contains { $0.contains("delete") }, "\(names)")
        XCTAssertTrue(names.contains("salesforce_remove_relationship"), "\(names)")
    }

    // Removing relationships (program members, contact roles)

    func testRemovingAMemberAndAContactRoleShowsNames() async throws {
        let fake = FakeSalesforce()
        let i = integration(fake)
        let t = tool(i, "salesforce_remove_relationship")
        let plan = try await t.makePlan(["ids": [.string(memberB), .string(roleB)]], scopeB)
        XCTAssertEqual(plan.rows.map(\.record), ["Jane Doe", "Alex Example"])
        XCTAssertEqual(plan.rows.map(\.old), ["2027.09 Brussels Study Tour", "Example Ministry 2027 (Official)"])
        XCTAssertEqual(plan.rows.map(\.new), ["removed", "removed"])
        XCTAssertFalse(plan.warnings.isEmpty)
        let shown = plan.rows.flatMap { [$0.record, $0.old ?? "", $0.new ?? ""] }.joined(separator: " ")
        XCTAssertTrue(RecordIdText.ids(in: shown).isEmpty, shown)
        let v = try await i.scopeViolations(plan.targets, in: scopeB)
        XCTAssertEqual(v, [])
        let out = try await t.run(["ids": [.string(memberB), .string(roleB)]], plan)
        XCTAssertEqual(fake.deleted, [memberB, roleB])
        XCTAssertEqual(out.summary, "Removed 2 relationship records")
        XCTAssertTrue(out.links.isEmpty)
    }

    func testMainRecordsCannotBeRemoved() async throws {
        let fake = FakeSalesforce()
        let t = tool(integration(fake), "salesforce_remove_relationship")
        for id in [leadInB, contactOnVisitB, accountX, programB, visitB, taskOnB, auditOnB] {
            do {
                _ = try await t.makePlan(["ids": [.string(memberB), .string(id)]], scopeB)
                XCTFail("expected refusal for \(id)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Only program members"), "\(error)")
            }
        }
        // even a plan put together by hand is refused before anything is deleted
        let forged = ActionPlan(title: "x", targets: [.existing(system: "salesforce", object: "Lead", id: leadInB)],
                                payload: ["ids": [.string(leadInB)]])
        do { _ = try await t.run(["ids": [.string(leadInB)]], forged); XCTFail("expected refusal") } catch {}
        XCTAssertEqual(fake.deleted, [])
    }

    func testRelationshipsOfAnotherProgramAreOutOfScope() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_remove_relationship").makePlan(["ids": [.string(memberA)]], scopeB)
        let v = try await i.scopeViolations(plan.targets, in: scopeB)
        XCTAssertEqual(v.count, 1)
        XCTAssertFalse(v[0].contains(memberA), v[0])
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
        XCTAssertTrue(v.contains { $0.hasPrefix("Account “") && $0.hasSuffix("” does not belong to the selected program") }, "\(v)")
        XCTAssertFalse(v.joined().contains(accountX))
    }

    func testTheAuditTrailIsProtectedFromBill() async throws {
        // an audit Task on the selected program can be neither changed nor deleted
        let existingAudit = try await violations([existing("Task", auditOnB)])
        XCTAssertEqual(existingAudit.count, 1)
        // nor can Bill create a Task that poses as an audit entry
        let fake = try await violations([new("Task", ["WhatId": .string(programB), "Subject": "Bill · Answer: all approved"])])
        XCTAssertEqual(fake.count, 1)
        XCTAssertTrue(fake[0].contains("reserved for the audit trail"))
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
                                            new("Report", ["Name": "Example"])])
        XCTAssertEqual(blocked.count, 6)
        XCTAssertTrue(blocked.contains("Report records are read-only for Bill"))
    }

    func testNewLeadsContactsAndAccountsMayBeCreatedRegardlessOfTheProgram() async throws {
        let ok = try await violations([new("Lead", ["LastName": "Doe", "Company": "Example University"]),
                                       new("Contact", ["LastName": "Doe", "AccountId": .string(accountX)]),
                                       new("Account", ["Name": "Example Agency"])])
        XCTAssertEqual(ok, [])
        // but existing people outside the program and existing organisations stay read-only
        let v = try await violations([existing("Lead", leadElsewhere), existing("Contact", contactElsewhere),
                                      existing("Account", accountX)])
        XCTAssertEqual(v.count, 3)
    }

    func testCreatingAnAccountWarnsAboutTheSameName() async throws {
        let fake = FakeSalesforce()
        let i = integration(fake)
        let t = tool(i, "salesforce_create")
        let twice = try await t.makePlan(["object": "Account", "records": [["Name": "Example Ministry"], ["Name": "Example Agency"]]])
        XCTAssertEqual(twice.warnings, ["An Account named “Example Ministry” already exists."])
        let plan = try await t.makePlan(["object": "Account", "records": [["Name": "Children's Example Agency"]]])
        XCTAssertEqual(plan.warnings, [])
        XCTAssertTrue(fake.queries.contains { $0.contains(#"'Children\'s Example Agency'"#) }, "\(fake.queries)")
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, [])
        _ = try await t.run(["object": "Account"], plan)
        XCTAssertEqual(fake.created.first?["attributes"]?["type"], "Account")
        XCTAssertEqual(fake.created.first?["Name"], "Children's Example Agency")
    }

    func testMovingAVisitToAnotherProgramIsBlocked() async throws {
        let i = integration(FakeSalesforce())
        let plan = try await tool(i, "salesforce_update").makePlan(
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
        let e = ChatEngine(provider: p, registry: ToolRegistry([integration(fake)]), scope: scopeB, allowsChanges: { true },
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

extension AssistantTool {
    func makePlan(_ args: JSONValue, _ scope: ProgramScope? = nil) async throws -> ActionPlan {
        guard let plan else { throw AppError("not a write tool") }
        return try await plan(args, scope)
    }
}

// MARK: - Copy host visits

private let visitA2 = sfid("006", 3)
private let accountY = sfid("001", 2)
private let roleA2 = sfid("00K", 2)

final class SalesforceCopyHostVisitsTests: XCTestCase {

    /// Program A (2026) has two visits: one with Example Ministry, which program B (2027) already hosts, and one
    /// with Example Agency, which has a speaker.
    private func makeFake() -> FakeSalesforce {
        let f = FakeSalesforce()
        f.records["Campaign"] = [["Id": .string(programA), "Name": "2026.09 Brussels Study Tour", "StartDate": "2026-09-01", "EndDate": "2026-09-10"],
                                 ["Id": .string(programB), "Name": "2027.09 Brussels Study Tour", "StartDate": "2027-09-06", "EndDate": "2027-09-15"]]
        f.records["Opportunity"]! += [["Id": .string(visitA2), "Name": "2026.09 Brussels Study Tour – Example Agency",
                                       "CampaignId": .string(programA), "AccountId": .string(accountY), "StageName": "Closed Won",
                                       "CloseDate": "2026-08-01", "Description": "Very good visit.", "Budget_Confirmed__c": true,
                                       "Probability": 100]]
        f.records["OpportunityContactRole"]! += [["Id": .string(roleA2), "OpportunityId": .string(visitA2), "ContactId": .string(contactElsewhere),
                                                  "Role": "Speaker", "IsPrimary": true, "Opportunity": ["CampaignId": .string(programA)]]]
        return f
    }

    private func copyTool(_ f: FakeSalesforce) -> AssistantTool { tool(integration(f), "salesforce_copy_host_visits") }

    func testPlanCopiesIntoTheSelectedProgramAndSkipsExistingHosts() async throws {
        let f = makeFake()
        let i = integration(f)
        let plan = try await tool(i, "salesforce_copy_host_visits").makePlan(["sourceProgramId": .string(programA)], scopeB)
        XCTAssertEqual(plan.title, "May I proceed to copy 1 host visit from “2026.09 Brussels Study Tour” into “2027.09 Brussels Study Tour”?")
        XCTAssertEqual(plan.rows.count, 1)
        XCTAssertEqual(plan.rows.first?.record, "2027.09 Brussels Study Tour – Example Agency")
        XCTAssertEqual(plan.rows.first?.old, "2026.09 Brussels Study Tour – Example Agency (Closed Won)")
        XCTAssertTrue(plan.rows.first?.new?.hasSuffix("1 contact role") ?? false)
        XCTAssertTrue(plan.warnings.first?.contains("Example Ministry 2026") ?? false, "the Ministry already hosts program B")

        guard case let .new(_, object, fields)? = plan.targets.first else { return XCTFail("no target") }
        XCTAssertEqual(object, "Opportunity")
        XCTAssertEqual(fields["CampaignId"]?.string, programB)
        XCTAssertEqual(fields["AccountId"]?.string, accountY)
        XCTAssertEqual(fields["StageName"]?.string, SFMap["hostVisit.stageIdentified"])
        XCTAssertTrue(fields["CloseDate"]?.string?.hasPrefix("2027-08") ?? false, "moved by about a year")
        XCTAssertNil(fields["Budget_Confirmed__c"], "checkboxes start empty")
        XCTAssertNil(fields["Probability"], "not creatable")
        XCTAssertTrue(fields["Description"]?.string?.contains("Very good visit.") ?? false)

        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, [])
        XCTAssertTrue(f.created.isEmpty, "planning writes nothing")
    }

    func testRunCreatesTheVisitThenItsContactRoles() async throws {
        let f = makeFake()
        let t = copyTool(f)
        let plan = try await t.makePlan(["sourceProgramId": .string(programA)], scopeB)
        let out = try await t.run([:], plan)
        XCTAssertEqual(f.created.count, 2)
        XCTAssertEqual(f.created[0]["attributes"]?["type"], "Opportunity")
        XCTAssertEqual(f.created[0]["CampaignId"]?.string, programB)
        XCTAssertEqual(f.created[1]["attributes"]?["type"], "OpportunityContactRole")
        XCTAssertEqual(f.created[1]["OpportunityId"]?.string, sfid("006", 100), "attached to the new visit")
        XCTAssertEqual(f.created[1]["ContactId"]?.string, contactElsewhere)
        XCTAssertEqual(f.created[1]["Role"], "Speaker")
        XCTAssertEqual(f.created[1]["IsPrimary"], true)
        XCTAssertEqual(out.summary, "Copied 1 host visit with 1 contact role")
        XCTAssertEqual(out.links.first?.url, "https://example.my.salesforce.com/\(sfid("006", 100))")
    }

    func testRefusals() async {
        let f = makeFake()
        let t = copyTool(f)
        func reason(_ args: JSONValue, _ scope: ProgramScope? = scopeB) async -> String {
            do { _ = try await t.makePlan(args, scope); return "" } catch { return error.localizedDescription }
        }
        let noProgram = await reason(["sourceProgramId": .string(programA)], nil)
        XCTAssertTrue(noProgram.contains("No program is selected"))
        let itself = await reason(["sourceProgramId": .string(programB + "AAA")])
        XCTAssertTrue(itself.contains("selected program itself"))
        let foreign = await reason(["sourceProgramId": .string(programA), "visitIds": [.string(visitA2), .string(visitB)]])
        XCTAssertTrue(foreign.contains("Not host visits of"))
        let allThere = await reason(["sourceProgramId": .string(programA), "visitIds": [.string(visitA)]])
        XCTAssertTrue(allThere.contains("already exist"))
        let bad = await reason(["sourceProgramId": "701' OR Name != '"])
        XCTAssertTrue(bad.contains("Invalid"))
        XCTAssertTrue(f.created.isEmpty)
    }

    func testOnlyTheGivenVisitsAreCopied() async throws {
        let f = makeFake()
        let plan = try await copyTool(f).makePlan(["sourceProgramId": .string(programA), "visitIds": [.string(visitA2)]], scopeB)
        XCTAssertEqual(plan.rows.map(\.record), ["2027.09 Brussels Study Tour – Example Agency"])
        XCTAssertTrue(f.queries.contains { $0.contains("Id IN ('\(visitA2)')") })
    }

    func testPayloadCannotRedirectVisitsToAnotherProgram() throws {
        let p = HostVisitCopy.Prepared(
            targetProgramId: programB,
            visits: [.init(sourceId: visitA2, sourceName: "x", sourceStage: "", fields: ["Name": "ok", "CampaignId": .string(programB)]),
                     .init(sourceId: visitA, sourceName: "y", sourceStage: "", fields: ["Name": "moved", "CampaignId": .string(programA)])],
            roles: [])
        let decoded = try HostVisitCopy.Prepared(json: p.json)
        XCTAssertEqual(decoded.visits.map(\.name), ["ok"])
    }
}
