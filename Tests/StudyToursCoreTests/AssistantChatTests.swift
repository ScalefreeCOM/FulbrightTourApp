import XCTest
@testable import StudyToursCore

// MARK: - Fakes

/// Replays scripted model turns and records what it was sent.
private final class ScriptedProvider: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [ChatTurn]
    private var _requests: [[AssistantMessage]] = []
    private var _tools: [[String]] = []
    private var _systems: [String] = []
    /// Returned once the script is used up.
    var fallback = ChatTurn(parts: [.text("Certainly.")], stop: .done)

    init(_ script: [ChatTurn]) { self.script = script }

    var requests: [[AssistantMessage]] { lock.withLock { _requests } }
    var toolNames: [[String]] { lock.withLock { _tools } }
    var systems: [String] { lock.withLock { _systems } }

    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        let turn: ChatTurn = lock.withLock {
            _requests.append(messages); _tools.append(tools.map(\.name)); _systems.append(system)
            return script.isEmpty ? fallback : script.removeFirst()
        }
        for case .text(let t) in turn.parts { onText(t) }
        return turn
    }
}

private final class Recorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [T] = []
    func add(_ t: T) { lock.withLock { _items.append(t) } }
    var items: [T] { lock.withLock { _items } }
}

private struct FakeIntegration: AssistantIntegration {
    var id = "fake"
    var displayName = "Fake System"
    var isConnected = true
    var systemNotes = "Fake notes: programs are called Campaigns."
    var tools: [AssistantTool]

    /// Test rule: existing records belong to a program when their id starts with the program id;
    /// new records when their CampaignId is the program id.
    func scopeViolations(_ targets: [RecordTarget], in scope: ProgramScope) async throws -> [String] {
        targets.compactMap { t in
            switch t {
            case let .existing(_, object, id):
                return id.hasPrefix(scope.programId) ? nil : "\(object) \(id) belongs to another program"
            case let .new(_, object, fields):
                return fields["CampaignId"]?.string == scope.programId ? nil : "new \(object) would belong to another program"
            }
        }
    }
}

/// An integration that defines no scope rules (uses the fail-closed default).
private struct RulelessIntegration: AssistantIntegration {
    var id = "plain"
    var displayName = "Plain System"
    var isConnected = true
    var systemNotes = ""
    var tools: [AssistantTool]
}

private let programB = ProgramScope(programId: "701B", programName: "2027.09 Brussels Study Tour", driveFolderId: "folderB")

private let objectSchema: JSONValue = ["type": "object", "properties": [:]]

private func call(_ id: String, _ name: String, _ args: JSONValue = [:]) -> ChatPart {
    .toolCall(id: id, name: name, arguments: args)
}

private func results(_ m: AssistantMessage) -> [(id: String, content: String, isError: Bool)] {
    m.parts.compactMap { if case let .toolResult(id, c, e) = $0 { return (id, c, e) }; return nil }
}

private func tempLog() -> AssistantLog {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("bill-log-\(UUID().uuidString).jsonl")
    return AssistantLog(url: url, user: "jane.doe")
}

// MARK: - Engine

final class ChatEngineTests: XCTestCase {

    private func engine(_ provider: ScriptedProvider, tools: [AssistantTool], scope: ProgramScope? = programB,
                        log: AssistantLog? = nil,
                        decision: ApprovalDecision = .approved,
                        approvals: Recorder<ActionPlan>? = nil,
                        events: Recorder<ChatEvent>? = nil,
                        allowsChanges: Bool = true) -> ChatEngine {
        ChatEngine(provider: provider, registry: ToolRegistry([FakeIntegration(tools: tools)]), scope: scope, log: log,
                   allowsChanges: { allowsChanges },
                   approve: { _, plan in approvals?.add(plan); return decision },
                   onEvent: { events?.add($0) })
    }

    func testPlainAnswerStreamsAndCompletes() async {
        let p = ScriptedProvider([ChatTurn(parts: [.text("Good morning. "), .text("Three visits are open.")], stop: .done, tokens: 42)])
        let events = Recorder<ChatEvent>()
        let out = await engine(p, tools: [], events: events).respond(system: "sys", history: [.user("Status?")])

        XCTAssertEqual(out.end, .completed)
        XCTAssertEqual(out.tokens, 42)
        XCTAssertEqual(out.messages.count, 1)
        XCTAssertEqual(out.messages[0].role, .assistant)
        XCTAssertEqual(out.messages[0].text, "Good morning. Three visits are open.")
        let deltas = events.items.compactMap { if case .textDelta(let t) = $0 { return t }; return nil }
        XCTAssertEqual(deltas, ["Good morning. ", "Three visits are open."])
        XCTAssertEqual(p.systems, ["sys"])
    }

    func testReadToolRunsAtOnceAndResultGoesBack() async {
        let lookup = AssistantTool.read("fake_lookup", "Looks up", schema: objectSchema) { args in
            ToolOutput(content: ["count": 3, "query": args["q"] ?? .null], summary: "Looked up — 3 records",
                       links: [ToolLink(title: "Record", url: "https://example.com/r1")])
        }
        let p = ScriptedProvider([
            ChatTurn(parts: [.text("One moment."), call("t1", "fake_lookup", ["q": "open"])], stop: .toolCalls, tokens: 10),
            ChatTurn(parts: [.text("There are three.")], stop: .done, tokens: 5),
        ])
        let log = tempLog()
        let events = Recorder<ChatEvent>()
        let approvals = Recorder<ActionPlan>()
        let out = await engine(p, tools: [lookup], log: log, approvals: approvals, events: events)
            .respond(system: "sys", history: [.user("How many?")])

        XCTAssertEqual(out.end, .completed)
        XCTAssertEqual(out.tokens, 15)
        XCTAssertEqual(out.messages.map(\.role), [.assistant, .user, .assistant])
        XCTAssertTrue(approvals.items.isEmpty, "read tools need no approval")

        let r = results(out.messages[1])
        XCTAssertEqual(r.count, 1)
        XCTAssertEqual(r[0].id, "t1")
        XCTAssertFalse(r[0].isError)
        XCTAssertEqual(JSONValue.parse(r[0].content), ["count": 3, "query": "open"])

        // second request carried the whole history including the result
        XCTAssertEqual(p.requests.count, 2)
        XCTAssertEqual(p.requests[1].count, 3)
        XCTAssertEqual(p.toolNames[0], ["fake_lookup"])

        let finished = events.items.compactMap { e -> (String, [ToolLink])? in
            if case let .toolFinished(_, _, s, l, _) = e { return (s, l) }; return nil
        }
        XCTAssertEqual(finished.first?.0, "Looked up — 3 records")
        XCTAssertEqual(finished.first?.1.first?.url, "https://example.com/r1")

        let entries = await log.entries()
        XCTAssertEqual(entries.map(\.event), [.toolCall, .result])
        XCTAssertEqual(entries[0].arguments, #"{"q":"open"}"#)
        XCTAssertEqual(entries[0].user, "jane.doe")
    }

    func testWhichToolsMayChangeData() {
        let lookup = AssistantTool.read("fake_lookup", "Looks up", schema: objectSchema) { _ in ToolOutput(content: [:], summary: "") }
        let r = ToolRegistry([FakeIntegration(tools: [lookup, updateTool(runs: Recorder())])])
        XCTAssertFalse(r.mayChangeData(tool: "fake_lookup"))
        XCTAssertTrue(r.mayChangeData(tool: "fake_update"))
        XCTAssertTrue(r.mayChangeData(tool: "gone_tool"))
    }

    private func updateTool(runs: Recorder<ActionPlan>) -> AssistantTool {
        .write("fake_update", "Updates", schema: objectSchema,
               plan: { args in
                   ActionPlan(title: BillPersona.approvalTitle("update 1 host visit"),
                              rows: [ChangeRow(object: "Opportunity", record: "Example Ministry", field: "StageName",
                                               old: "Identified", new: args["stage"]?.string)],
                              targets: [.existing(system: "fake", object: "Opportunity", id: args["id"]?.string ?? "701B-006A")],
                              payload: ["id": args["id"] ?? "701B-006A"])
               },
               run: { _, plan in
                   runs.add(plan)
                   return ToolOutput(content: ["updated": 1], summary: "Updated 1 Opportunity")
               })
    }

    func testWriteToolRunsOnlyAfterApprovalWithThePlan() async {
        let runs = Recorder<ActionPlan>()
        let approvals = Recorder<ActionPlan>()
        let p = ScriptedProvider([
            ChatTurn(parts: [call("w1", "fake_update", ["stage": "Confirmed"])], stop: .toolCalls),
            ChatTurn(parts: [.text("Done.")], stop: .done),
        ])
        let log = tempLog()
        let out = await engine(p, tools: [updateTool(runs: runs)], log: log, decision: .approved, approvals: approvals)
            .respond(system: "", history: [.user("Confirm it.")])

        XCTAssertEqual(out.end, .completed)
        XCTAssertEqual(approvals.items.count, 1)
        XCTAssertEqual(approvals.items[0].title, "May I proceed to update 1 host visit?")
        XCTAssertEqual(approvals.items[0].rows.first?.new, "Confirmed")
        XCTAssertEqual(runs.items, approvals.items, "run receives exactly the approved plan")
        XCTAssertEqual(JSONValue.parse(results(out.messages[1])[0].content), ["updated": 1])

        let entries = await log.entries()
        XCTAssertEqual(entries.map(\.event), [.toolCall, .plan, .decision, .result])
        XCTAssertEqual(entries[2].decision, .approved)
        XCTAssertTrue(entries[1].summary?.contains("Example Ministry.StageName: Identified → Confirmed") ?? false)
    }

    func testReadOnlyByDefault() {
        let e = ChatEngine(provider: ScriptedProvider([]), registry: ToolRegistry([]), scope: programB, approve: { _, _ in .approved })
        XCTAssertFalse(e.allowsChanges())
        XCTAssertFalse(ChangePermission().allowsChanges)
    }

    func testReadOnlyModeBlocksChangesBeforePlanningButNotReads() async {
        let runs = Recorder<ActionPlan>()
        let approvals = Recorder<ActionPlan>()
        let lookup = AssistantTool.read("fake_lookup", "Looks up", schema: objectSchema) { _ in ToolOutput(content: ["count": 1], summary: "ok") }
        let p = ScriptedProvider([
            ChatTurn(parts: [call("r1", "fake_lookup", ["q": "x"]), call("w1", "fake_update", ["stage": "Confirmed"])], stop: .toolCalls),
            ChatTurn(parts: [.text("Changes are not allowed at the moment.")], stop: .done),
        ])
        let log = tempLog()
        let out = await engine(p, tools: [lookup, updateTool(runs: runs)], log: log, approvals: approvals, allowsChanges: false)
            .respond(system: "", history: [.user("Confirm it.")])
        let r = results(out.messages[1])
        XCTAssertFalse(r[0].isError, "reading still works")
        XCTAssertTrue(r[1].isError)
        XCTAssertTrue(r[1].content.contains("read_only_mode"))
        XCTAssertTrue(approvals.items.isEmpty, "the user is not asked")
        XCTAssertTrue(runs.items.isEmpty)
        let entries = await log.entries()
        XCTAssertFalse(entries.contains { $0.event == .plan }, "no plan was made")
    }

    func testSwitchingToReadOnlyWhileTheCardIsOpenStopsTheChange() async {
        let runs = Recorder<ActionPlan>()
        let permission = ChangePermission()
        permission.set(true)
        let p = ScriptedProvider([
            ChatTurn(parts: [call("w1", "fake_update", ["stage": "Confirmed"])], stop: .toolCalls),
            ChatTurn(parts: [.text("Understood.")], stop: .done),
        ])
        let e = ChatEngine(provider: p, registry: ToolRegistry([FakeIntegration(tools: [updateTool(runs: runs)])]), scope: programB,
                           allowsChanges: { permission.allowsChanges },
                           approve: { _, _ in permission.set(false); return .approved })
        let out = await e.respond(system: "", history: [.user("Confirm it.")])
        XCTAssertTrue(results(out.messages[1])[0].content.contains("read_only_mode"))
        XCTAssertTrue(runs.items.isEmpty)
    }

    func testRejectedWriteDoesNotRunAndTellsTheModel() async {
        let runs = Recorder<ActionPlan>()
        let p = ScriptedProvider([
            ChatTurn(parts: [call("w1", "fake_update", ["stage": "Declined"])], stop: .toolCalls),
            ChatTurn(parts: [.text("Very well, I shall leave it as it is.")], stop: .done),
        ])
        let log = tempLog()
        let out = await engine(p, tools: [updateTool(runs: runs)], log: log, decision: .rejected)
            .respond(system: "", history: [.user("Decline it.")])

        XCTAssertEqual(out.end, .completed)
        XCTAssertTrue(runs.items.isEmpty)
        let r = results(out.messages[1])[0]
        XCTAssertFalse(r.isError)
        XCTAssertEqual(JSONValue.parse(r.content)["status"], "rejected_by_user")
        let entries = await log.entries()
        XCTAssertEqual(entries.map(\.event), [.toolCall, .plan, .decision, .result])
        XCTAssertEqual(entries[2].decision, .rejected)
    }

    func testUnknownToolAndToolErrorsGoBackAsErrors() async {
        let failing = AssistantTool.read("fake_fail", "Fails", schema: objectSchema) { _ in
            throw AppError("INVALID_FIELD: No such column 'Foo__c'")
        }
        let p = ScriptedProvider([
            ChatTurn(parts: [call("a", "fake_missing"), call("b", "fake_fail")], stop: .toolCalls),
            ChatTurn(parts: [.text("My apologies; let me correct that.")], stop: .done),
        ])
        let out = await engine(p, tools: [failing]).respond(system: "", history: [.user("Go")])

        XCTAssertEqual(out.end, .completed)
        let r = results(out.messages[1])
        XCTAssertEqual(r.map(\.id), ["a", "b"])
        XCTAssertTrue(r.allSatisfy(\.isError))
        XCTAssertTrue(r[0].content.contains("Unknown tool fake_missing"))
        XCTAssertTrue(r[1].content.contains("No such column"))
    }

    func testRoundLimitKeepsHistoryValid() async {
        let ping = AssistantTool.read("fake_ping", "Ping", schema: objectSchema) { _ in
            ToolOutput(content: "pong", summary: "pong")
        }
        let p = ScriptedProvider([])
        p.fallback = ChatTurn(parts: [call("x", "fake_ping")], stop: .toolCalls)
        var e = engine(p, tools: [ping])
        e.maxRounds = 3
        let out = await e.respond(system: "", history: [.user("Loop")])

        XCTAssertEqual(out.end, .roundLimit)
        XCTAssertEqual(p.requests.count, 3)
        XCTAssertEqual(out.messages.count, 6)
        XCTAssertEqual(out.messages.last?.role, .user, "every tool call has its result")
    }

    func testTruncatedReplyDropsIncompleteToolCalls() async {
        let p = ScriptedProvider([ChatTurn(parts: [.text("The list is long"), call("t", "fake_ping")], stop: .truncated)])
        let out = await engine(p, tools: []).respond(system: "", history: [.user("All of it")])
        XCTAssertEqual(out.end, .truncated)
        XCTAssertEqual(out.messages.count, 1)
        XCTAssertTrue(out.messages[0].toolCalls.isEmpty)
        XCTAssertEqual(out.messages[0].text, "The list is long")
    }

    func testRefusalEnds() async {
        let p = ScriptedProvider([ChatTurn(parts: [], stop: .refused)])
        let out = await engine(p, tools: []).respond(system: "", history: [.user("…")])
        XCTAssertEqual(out.end, .refused)
        XCTAssertTrue(out.messages.isEmpty)
    }

    func testProviderErrorFails() async {
        final class Broken: ChatProvider {
            func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
                      onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
                throw AppError("Claude: overloaded")
            }
        }
        let e = ChatEngine(provider: Broken(), registry: ToolRegistry([]), scope: nil, approve: { _, _ in .rejected })
        let out = await e.respond(system: "", history: [.user("Hi")])
        XCTAssertEqual(out.end, .failed("Claude: overloaded"))
    }

    func testStopDuringToolsAnswersEveryCallAndEnds() async {
        let stopper = AssistantTool.read("fake_stop", "Stops", schema: objectSchema) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return ToolOutput(content: "ran", summary: "ran")
        }
        let p = ScriptedProvider([ChatTurn(parts: [call("1", "fake_stop"), call("2", "fake_stop")], stop: .toolCalls)])
        let e = engine(p, tools: [stopper])
        let out = await Task { await e.respond(system: "", history: [.user("Go")]) }.value

        XCTAssertEqual(out.end, .cancelled)
        XCTAssertEqual(p.requests.count, 1, "no further model request after Stop")
        let r = results(out.messages[1])
        XCTAssertEqual(r.map(\.id), ["1", "2"])
        XCTAssertFalse(r[0].isError)
        XCTAssertTrue(r[1].isError)
        XCTAssertTrue(r[1].content.contains("Stopped"))
    }

    func testResultsAreRedactedAndCapped() async {
        let leaky = AssistantTool.read("fake_leak", "Leaks", schema: objectSchema) { _ in
            ToolOutput(content: ["a_note": "Document C01X23456 on file", "filler": .string(String(repeating: "a", count: 500))],
                       summary: "Read 1 record")
        }
        let p = ScriptedProvider([ChatTurn(parts: [call("1", "fake_leak")], stop: .toolCalls)])
        var e = engine(p, tools: [leaky])
        e.maxResultCharacters = 200
        let out = await e.respond(system: "", history: [.user("Read")])
        let content = results(out.messages[1])[0].content
        XCTAssertFalse(content.contains("C01X23456"))
        XCTAssertTrue(content.contains("[REDACTED]"))
        XCTAssertTrue(content.contains("Result truncated after 200 characters"))
        XCTAssertLessThan(content.count, 400)
    }

    func testRecordIdsAndLinksReachTheModelIntact() async {
        let record = AssistantTool.read("fake_record", "Record", schema: objectSchema) { _ in
            ToolOutput(content: ["records": [["Id": "00vJz00000AbCdE1AAB", "Name": "Jane Doe",
                                              "link": "https://example.my.salesforce.com/00vJz00000AbCdE1AAB",
                                              "note": "Passport C01X23456 checked"]]],
                       summary: "Queried CampaignMember — 1 record")
        }
        let p = ScriptedProvider([ChatTurn(parts: [call("1", "fake_record")], stop: .toolCalls)])
        let out = await engine(p, tools: [record]).respond(system: "", history: [.user("Find")])
        let content = results(out.messages[1])[0].content
        XCTAssertTrue(content.contains("00vJz00000AbCdE1AAB"), "the id Bill needs to delete the record")
        XCTAssertTrue(content.contains("salesforce.com"))
        XCTAssertFalse(content.contains("C01X23456"), "numbers in free text are still masked")
    }

    // MARK: Program scope

    private func createVisitsTool(runs: Recorder<ActionPlan>) -> AssistantTool {
        .write("fake_create_visits", "Creates host visits in a program", schema: objectSchema,
               plan: { args in
                   let program = args["programId"]?.string ?? ""
                   return ActionPlan(title: BillPersona.approvalTitle("create 2 host visits"),
                                     targets: [.new(system: "fake", object: "Opportunity", fields: ["CampaignId": .string(program)]),
                                               .new(system: "fake", object: "Opportunity", fields: ["CampaignId": .string(program)])])
               },
               run: { _, plan in
                   runs.add(plan)
                   return ToolOutput(content: ["created": 2], summary: "Created 2 Opportunities")
               })
    }

    private func blocked(_ out: ChatOutcome) -> JSONValue? {
        guard out.messages.count > 1, let r = results(out.messages[1]).first, r.isError else { return nil }
        let v = JSONValue.parse(r.content)
        return v["error"] == "outside_selected_program" ? v : nil
    }

    func testCopyFromOtherProgramIntoSelectedProgramIsAllowed() async {
        // Program B is selected: read visits of program A, create them in B.
        let readA = AssistantTool.read("fake_list_visits", "Lists visits", schema: objectSchema) { args in
            ToolOutput(content: ["program": args["programId"] ?? .null, "visits": ["701A-006X", "701A-006Y"]],
                       summary: "Read 2 visits of program A")
        }
        let runs = Recorder<ActionPlan>()
        let approvals = Recorder<ActionPlan>()
        let p = ScriptedProvider([
            ChatTurn(parts: [call("r", "fake_list_visits", ["programId": "701A"])], stop: .toolCalls),
            ChatTurn(parts: [call("w", "fake_create_visits", ["programId": "701B"])], stop: .toolCalls),
            ChatTurn(parts: [.text("The two visits have been copied.")], stop: .done),
        ])
        let out = await engine(p, tools: [readA, createVisitsTool(runs: runs)], approvals: approvals)
            .respond(system: "", history: [.user("Copy the visits from A.")])
        XCTAssertEqual(out.end, .completed)
        XCTAssertFalse(results(out.messages[1])[0].isError, "reading another program is allowed")
        XCTAssertEqual(approvals.items.count, 1)
        XCTAssertEqual(runs.items.count, 1)
    }

    func testWritingToAnotherProgramIsBlockedBeforeApproval() async {
        let runs = Recorder<ActionPlan>()
        let approvals = Recorder<ActionPlan>()
        let log = tempLog()
        let p = ScriptedProvider([
            ChatTurn(parts: [call("w", "fake_create_visits", ["programId": "701A"])], stop: .toolCalls),
            ChatTurn(parts: [.text("I would respectfully note that program A must be selected first.")], stop: .done),
        ])
        let out = await engine(p, tools: [createVisitsTool(runs: runs)], log: log, approvals: approvals)
            .respond(system: "", history: [.user("Create them in A.")])
        let b = blocked(out)
        XCTAssertNotNil(b)
        XCTAssertEqual(b?["selected_program"], "\"2027.09 Brussels Study Tour\"")
        XCTAssertEqual(b?["reasons"]?.array?.count, 2)
        XCTAssertTrue(approvals.items.isEmpty, "the user is not even asked")
        XCTAssertTrue(runs.items.isEmpty)
        let entries = await log.entries()
        XCTAssertEqual(entries.map(\.event), [.toolCall, .plan, .error])
    }

    func testUpdatingARecordOfAnotherProgramIsBlocked() async {
        let runs = Recorder<ActionPlan>()
        let p = ScriptedProvider([ChatTurn(parts: [call("w", "fake_update", ["id": "701A-006Z", "stage": "Confirmed"])], stop: .toolCalls)])
        let out = await engine(p, tools: [updateTool(runs: runs)]).respond(system: "", history: [.user("Confirm it.")])
        XCTAssertNotNil(blocked(out))
        XCTAssertTrue(runs.items.isEmpty)
    }

    func testNoSelectedProgramMeansNoChanges() async {
        let runs = Recorder<ActionPlan>()
        let p = ScriptedProvider([ChatTurn(parts: [call("w", "fake_update", ["stage": "Confirmed"])], stop: .toolCalls)])
        let out = await engine(p, tools: [updateTool(runs: runs)], scope: nil).respond(system: "", history: [.user("Go")])
        XCTAssertTrue(blocked(out)?["reasons"]?.array?.first?.string?.contains("No program is selected") ?? false)
        XCTAssertTrue(runs.items.isEmpty)
    }

    func testPlansWithoutTargetsOrUnknownSystemsAreBlocked() async {
        let runs = Recorder<ActionPlan>()
        func tool(_ name: String, _ targets: [RecordTarget]) -> AssistantTool {
            .write(name, "", schema: objectSchema,
                   plan: { _ in ActionPlan(title: "x", targets: targets) },
                   run: { _, p in runs.add(p); return ToolOutput(content: .null, summary: "") })
        }
        let p = ScriptedProvider([ChatTurn(parts: [call("a", "fake_none"), call("b", "fake_elsewhere")], stop: .toolCalls)])
        let out = await engine(p, tools: [tool("fake_none", []),
                                          tool("fake_elsewhere", [.existing(system: "stripe", object: "Invoice", id: "701B-in")])])
            .respond(system: "", history: [.user("Go")])
        let r = results(out.messages[1])
        XCTAssertTrue(r[0].content.contains("does not say which records"))
        XCTAssertTrue(r[1].content.contains("stripe is not connected"))
        XCTAssertTrue(runs.items.isEmpty)
    }

    func testIntegrationWithoutScopeRulesCannotChangeAnything() async throws {
        let plan = ActionPlan(title: "x", targets: [.existing(system: "plain", object: "Thing", id: "701B-1")])
        let reasons = try await ToolRegistry([RulelessIntegration(tools: [])]).scopeViolations(of: plan, in: programB)
        XCTAssertEqual(reasons, ["Thing 701B-1: Plain System has no rules for changing records yet"])
    }
}

// MARK: - Registry

final class ToolRegistryTests: XCTestCase {
    private func noop(_ name: String, schema: JSONValue = objectSchema) -> AssistantTool {
        .read(name, "", schema: schema) { _ in ToolOutput(content: .null, summary: "") }
    }

    func testValidIntegrationHasNoErrors() {
        XCTAssertEqual(ToolRegistry([FakeIntegration(tools: [noop("fake_a"), noop("fake_b")])]).validationErrors(), [])
    }

    func testDetectsBadToolDefinitions() {
        let writeWithoutPlan = AssistantTool(spec: ToolSpec(name: "fake_w", description: "", inputSchema: objectSchema, kind: .write),
                                             run: { _, _ in ToolOutput(content: .null, summary: "") })
        let errors = ToolRegistry([
            FakeIntegration(tools: [noop("fake_a"), noop("fake_a"), noop("other_b"), noop("fake bad"),
                                    noop("fake_s", schema: ["type": "string"]), writeWithoutPlan]),
        ]).validationErrors()
        XCTAssertTrue(errors.contains("fake_a: duplicate tool name"))
        XCTAssertTrue(errors.contains("other_b: should start with fake_"))
        XCTAssertTrue(errors.contains("fake bad: invalid tool name"))
        XCTAssertTrue(errors.contains("fake_s: input schema must be an object"))
        XCTAssertTrue(errors.contains("fake_w: write tool without a plan"))
    }

    func testToolListIsStableAcrossConnections() {
        let r = ToolRegistry([FakeIntegration(tools: [noop("fake_a")]),
                              FakeIntegration(id: "off", isConnected: false, tools: [noop("off_a")])])
        XCTAssertEqual(r.tools.map(\.spec.name), ["fake_a", "off_a"], "offered even when disconnected")
        XCTAssertEqual(r.owner(ofTool: "off_a")?.id, "off")
        XCTAssertNil(r.integration(id: "off"), "but not usable for changes")
    }

    func testCallingADisconnectedSystemReturnsAnError() async {
        let ran = Recorder<String>()
        let tool = AssistantTool.read("off_a", "", schema: objectSchema) { _ in ran.add("ran"); return ToolOutput(content: .null, summary: "") }
        let p = ScriptedProvider([ChatTurn(parts: [call("1", "off_a")], stop: .toolCalls)])
        let e = ChatEngine(provider: p, registry: ToolRegistry([FakeIntegration(id: "off", displayName: "Stripe", isConnected: false, tools: [tool])]),
                           scope: programB, approve: { _, _ in .approved })
        let out = await e.respond(system: "", history: [.user("Go")])
        let r = results(out.messages[1])[0]
        XCTAssertTrue(r.isError)
        XCTAssertTrue(r.content.contains("Stripe is not connected"))
        XCTAssertTrue(ran.items.isEmpty)
    }

    func testMissingRequiredArgumentsAreRejectedBeforeRunning() async {
        let ran = Recorder<String>()
        let tool = AssistantTool.read("fake_q", "", schema: ["type": "object", "properties": ["soql": ["type": "string"]], "required": ["soql"]]) { _ in
            ran.add("ran"); return ToolOutput(content: .null, summary: "")
        }
        let p = ScriptedProvider([ChatTurn(parts: [call("1", "fake_q", [:]), call("2", "fake_q", .string("{broken"))], stop: .toolCalls)])
        let e = ChatEngine(provider: p, registry: ToolRegistry([FakeIntegration(tools: [tool])]), scope: programB, approve: { _, _ in .approved })
        let out = await e.respond(system: "", history: [.user("Go")])
        let r = results(out.messages[1])
        XCTAssertTrue(r[0].content.contains("Missing required argument(s): soql"))
        XCTAssertTrue(r[1].content.contains("INVALID_JSON"))
        XCTAssertTrue(ran.items.isEmpty)
    }
}

// MARK: - Model

final class AssistantModelTests: XCTestCase {
    func testJSONValueFromFoundationKeepsBoolsAndNumbersApart() {
        let raw = try! JSONSerialization.jsonObject(with: Data(#"{"a":true,"b":1,"c":1.5,"d":"x","e":null,"f":[0,false]}"#.utf8))
        let v = JSONValue(any: raw)
        XCTAssertEqual(v, ["a": true, "b": 1, "c": .number(1.5), "d": "x", "e": nil, "f": [0, false]])
        XCTAssertEqual(v.jsonString, #"{"a":true,"b":1,"c":1.5,"d":"x","e":null,"f":[0,false]}"#)
        XCTAssertEqual(JSONValue.parse("not json"), "not json")
        XCTAssertEqual(JSONValue.string("x").jsonString, #""x""#)
    }

    func testConversationRoundTripsThroughCodable() throws {
        let msgs: [AssistantMessage] = [
            .user("Kindly list the open visits."),
            AssistantMessage(role: .assistant, parts: [.opaque(["type": "thinking", "signature": "abc"]), .text("Certainly."),
                                                       call("t1", "fake_lookup", ["limit": 5])]),
            AssistantMessage(role: .user, parts: [.toolResult(id: "t1", content: "{}", isError: false)]),
        ]
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        let back = try d.decode([AssistantMessage].self, from: e.encode(msgs))
        XCTAssertEqual(back.map(\.parts), msgs.map(\.parts))
        XCTAssertEqual(back[1].toolCalls.first?.name, "fake_lookup")
        XCTAssertEqual(back[1].text, "Certainly.")
    }
}

// MARK: - Persona

final class BillPersonaTests: XCTestCase {
    func testSystemPromptIsStableAndHasVoiceAndNotes() {
        let s = BillPersona.systemPrompt(integrations: [FakeIntegration(tools: [])])
        XCTAssertEqual(s, BillPersona.systemPrompt(integrations: [FakeIntegration(tools: [])]))
        XCTAssertTrue(s.contains("experienced diplomat"))
        XCTAssertTrue(s.contains("\"Sie\""))
        XCTAssertTrue(s.contains("passport"))
        XCTAssertTrue(s.contains("# Fake System\nFake notes"))
        XCTAssertTrue(s.contains("you are not him"))
        XCTAssertTrue(s.contains("glad and honoured"))
        XCTAssertTrue(s.contains("you are a servant"))
        XCTAssertTrue(s.contains("bear a senator's responsibilities"))
        XCTAssertTrue(s.contains("happy to serve it"))
        XCTAssertTrue(s.contains("transatlantic friendship"))
        XCTAssertTrue(s.contains("never use crude, offensive or disparaging language"))
        XCTAssertTrue(s.contains("Everything else is read-only"))
        XCTAssertFalse(s.contains("Today is"), "nothing time-dependent in the fixed prompt")
    }

    func testContextNoteHasSituation() {
        let day = ISO8601DateFormatter().date(from: "2027-03-15T10:00:00Z")!
        let ctx = BillPersona.Context(programName: "2027.09 Brussels Study Tour", programId: "701EXAMPLE",
                                      phase: .outreach, today: day, userName: "Jane Doe")
        let n = BillPersona.contextNote(ctx, connected: ["Salesforce", "Google"])
        XCTAssertTrue(n.contains("2027.09 Brussels Study Tour"))
        XCTAssertTrue(n.contains("701EXAMPLE"))
        XCTAssertTrue(n.contains("Host Outreach & Confirmation"))
        XCTAssertTrue(n.contains("Monday, 15 March 2027"))
        XCTAssertTrue(n.contains("Jane Doe"))
        XCTAssertTrue(n.contains("Only this program's records can be changed"))
        XCTAssertTrue(n.contains("Connected systems: Salesforce, Google"))
    }

    func testContextNoteStatesTheReadOnlyMode() {
        XCTAssertTrue(BillPersona.contextNote(BillPersona.Context(), connected: []).contains("Read-only mode is on"))
        XCTAssertTrue(BillPersona.contextNote(BillPersona.Context(allowsChanges: true), connected: []).contains("Changes are allowed"))
        XCTAssertTrue(BillPersona.voice.contains("Only the user can switch it"))
    }

    func testContextNoteWithoutProgramOrSystems() {
        let n = BillPersona.contextNote(BillPersona.Context(), connected: [])
        XCTAssertTrue(n.contains("No program is selected"))
        XCTAssertTrue(n.contains("Nothing can be changed until a program is selected"))
        XCTAssertTrue(n.contains("No systems are connected"))
    }

    func testGreetingByTimeOfDay() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        func at(_ h: Int) -> Date { cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: h))! }
        XCTAssertEqual(BillPersona.greeting(at: at(9), calendar: cal), "Good morning. How may I be of service to the delegation today?")
        XCTAssertTrue(BillPersona.greeting(at: at(14), calendar: cal).hasPrefix("Good afternoon."))
        XCTAssertTrue(BillPersona.greeting(at: at(20), calendar: cal).hasPrefix("Good evening."))
    }

    func testSuggestedPromptsForEveryPhaseAreFormal() {
        for phase in [nil] + PhaseID.allCases.map(Optional.some) {
            let prompts = BillPersona.suggestedPrompts(for: phase)
            XCTAssertFalse(prompts.isEmpty)
            XCTAssertFalse(prompts.contains { $0.contains("!") })
        }
    }

    func testApprovalTitle() {
        XCTAssertEqual(BillPersona.approvalTitle("update 3 host visits"), "May I proceed to update 3 host visits?")
        XCTAssertEqual(BillPersona.approvalTitle("create a Google Doc."), "May I proceed to create a Google Doc?")
        XCTAssertEqual(BillPersona.approvalTitle("  "), "May I proceed?")
    }
}
