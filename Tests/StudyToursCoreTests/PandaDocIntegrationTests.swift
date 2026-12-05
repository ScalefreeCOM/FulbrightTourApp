import XCTest
@testable import StudyToursCore

private let programB = "701000000000002"
private let visitB = "006000000000002"
private let visitA = "006000000000001"
private let letterB = "DocLetterB0000000001"
private let letterA = "DocLetterA0000000001"
private let signedB = "DocSignedB0000000001"

private final class FakePandaDoc: PandaDocAPI, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sent: [(id: String, subject: String, message: String)] = []
    private(set) var listed: [(String?, String?)] = []

    func doc(_ id: String, _ name: String, _ status: String, opp: String) -> JSONValue {
        ["id": .string(id), "name": .string(name), "status": .string(status),
         "recipients": [["first_name": "Jane", "last_name": "Doe", "email": "jane.doe@example.com", "role": "Signer1", "has_completed": false]],
         "metadata": ["salesforce_opportunity_id": .string(opp)], "tags": ["invitation-letter"]]
    }
    var docs: [String: JSONValue] {
        [letterB: doc(letterB, "Invitation letter – Example Agency 2027", "document.draft", opp: visitB),
         letterA: doc(letterA, "Invitation letter – Example Agency 2026", "document.draft", opp: visitA),
         signedB: doc(signedB, "Invitation letter – Example Ministry 2027", "document.completed", opp: visitB)]
    }
    func listDocuments(query: String?, opportunityId: String?) async throws -> JSONValue {
        lock.withLock { listed.append((query, opportunityId)) }
        return ["results": .array(docs.values.sorted { ($0["id"]?.string ?? "") < ($1["id"]?.string ?? "") })]
    }
    func documentDetails(_ id: String) async throws -> JSONValue {
        guard let d = docs[id] else { throw AppError("not found") }
        return d
    }
    func sendDocument(_ id: String, subject: String, message: String) async throws {
        lock.withLock { sent.append((id, subject, message)) }
    }
}

/// Answers only the scope query: which of the given Opportunities belong to the program.
private struct ProgramVisits: SalesforceAPI {
    let instanceURL = "https://example.my.salesforce.com"
    func queryPage(_ soql: String) async throws -> JSONValue {
        let hit = soql.contains("'\(visitB)'") && soql.contains("CampaignId = '\(programB)'")
        return ["totalSize": .number(hit ? 1 : 0), "done": true, "records": hit ? [["Id": .string(visitB)]] : []]
    }
    func describeObject(_ name: String) async throws -> JSONValue { [:] }
    func describeGlobal() async throws -> JSONValue { [:] }
    func compositeCreate(_ records: [JSONValue]) async throws -> [JSONValue] { [] }
    func compositeUpdate(_ records: [JSONValue]) async throws -> [JSONValue] { [] }
    func compositeDelete(_ ids: [String]) async throws -> [JSONValue] { [] }
}

private let scopeB = ProgramScope(programId: programB, programName: "2027.09 Brussels Study Tour")

final class PandaDocToolTests: XCTestCase {
    private func integration(_ p: FakePandaDoc, salesforce: Bool = true) -> PandaDocIntegration {
        PandaDocIntegration(api: p, salesforce: salesforce ? ProgramVisits() : nil, isConnected: { true })
    }
    private func tool(_ i: PandaDocIntegration, _ n: String) -> AssistantTool { i.tools.first { $0.spec.name == n }! }

    func testToolDefinitionsAreValid() {
        XCTAssertEqual(ToolRegistry([integration(FakePandaDoc())]).validationErrors(), [])
    }

    func testListAndDetails() async throws {
        let p = FakePandaDoc()
        let i = integration(p)
        let list = try await tool(i, "pandadoc_list_documents").run(["query": "Invitation", "opportunityId": .string(visitB)], nil)
        XCTAssertEqual(list.content["documents"]?.array?.count, 3)
        XCTAssertEqual(p.listed.first?.0, "Invitation")
        XCTAssertEqual(p.listed.first?.1, visitB)
        let d = try await tool(i, "pandadoc_get_document").run(["id": .string(signedB)], nil)
        XCTAssertEqual(d.content["status"], "document.completed")
        XCTAssertEqual(d.content["recipients"]?.array?.first?["name"], "Jane Doe")
        XCTAssertEqual(d.summary, "PandaDoc “Invitation letter – Example Ministry 2027”: document.completed")
        do { _ = try await tool(i, "pandadoc_list_documents").run(["opportunityId": "006' OR 1=1"], nil); XCTFail() } catch {}
    }

    func testSendADraftOfTheSelectedProgram() async throws {
        let p = FakePandaDoc()
        let i = integration(p)
        let t = tool(i, "pandadoc_send")
        let plan = try await t.makePlan(["id": .string(letterB), "subject": "Please sign", "message": "Kindly sign the letter."], scopeB)
        XCTAssertEqual(plan.title, "May I proceed to send “Invitation letter – Example Agency 2027” for signature?")
        XCTAssertEqual(plan.rows.first?.new, "Jane Doe <jane.doe@example.com>")
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scopeB)
        XCTAssertEqual(v, [])
        _ = try await t.run([:], plan)
        XCTAssertEqual(p.sent.first?.id, letterB)
        XCTAssertEqual(p.sent.first?.message, "Kindly sign the letter.")
    }

    func testOtherProgramsAndSignedDocumentsAreNotSent() async throws {
        let p = FakePandaDoc()
        let i = integration(p)
        let t = tool(i, "pandadoc_send")
        let planA = try await t.makePlan(["id": .string(letterA), "subject": "s", "message": "m"], scopeB)
        let v = try await ToolRegistry([i]).scopeViolations(of: planA, in: scopeB)
        XCTAssertEqual(v, ["document \(letterA): its host visit does not belong to the selected program"])
        do { _ = try await t.makePlan(["id": .string(signedB), "subject": "s", "message": "m"], scopeB); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("only drafts")) }
        let noSalesforce = try await integration(p, salesforce: false)
            .scopeViolations([.existing(system: "pandadoc", object: "document", id: letterB)], in: scopeB)
        XCTAssertEqual(noSalesforce.count, 1)
    }

    func testSendingFollowsTheReadOnlySwitch() async {
        let p = FakePandaDoc()
        let e = ChatEngine(provider: OneCall(.toolCall(id: "1", name: "pandadoc_send",
                                                       arguments: ["id": .string(letterB), "subject": "s", "message": "m"])),
                           registry: ToolRegistry([integration(p)]), scope: scopeB, approve: { _, _ in .approved })
        let out = await e.respond(system: "", history: [.user("Send it")])
        guard case let .toolResult(_, content, _)? = out.messages[1].parts.first else { return XCTFail() }
        XCTAssertTrue(content.contains("read_only_mode"))
        XCTAssertTrue(p.sent.isEmpty)
    }
}

private final class OneCall: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var first: ChatPart?
    init(_ p: ChatPart) { first = p }
    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        lock.withLock {
            defer { first = nil }
            return first.map { ChatTurn(parts: [$0], stop: .toolCalls) } ?? ChatTurn(parts: [.text("…")], stop: .done)
        }
    }
}
