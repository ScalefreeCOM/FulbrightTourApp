import XCTest
@testable import StudyToursCore

// Drive tree:  root (other) ─ programFolder ─ letters ─ deep
//                          └ otherFolder
private let programFolder = "folderProgram0001"
private let lettersFolder = "folderLetters0001"
private let deepFolder = "folderDeep00000001"
private let otherFolder = "folderOther000001"
private let agendaDoc = "docAgenda00000001"
private let sheet = "sheetBudget000001"
private let folderMime = "application/vnd.google-apps.folder"
private let docMime = "application/vnd.google-apps.document"

private final class FakeGoogle: GoogleAPI, @unchecked Sendable {
    private let lock = NSLock()
    var files: [String: JSONValue] = [
        programFolder: ["id": .string(programFolder), "name": "2027.09 Brussels Study Tour", "mimeType": .string(folderMime), "parents": ["rootFolder00000001"], "webViewLink": .string("https://drive.google.com/drive/folders/\(programFolder)")],
        lettersFolder: ["id": .string(lettersFolder), "name": "Letters", "mimeType": .string(folderMime), "parents": [.string(programFolder)]],
        deepFolder: ["id": .string(deepFolder), "name": "Drafts", "mimeType": .string(folderMime), "parents": [.string(lettersFolder)]],
        otherFolder: ["id": .string(otherFolder), "name": "2026.09 Brussels Study Tour", "mimeType": .string(folderMime), "parents": ["rootFolder00000001"]],
        agendaDoc: ["id": .string(agendaDoc), "name": "Agenda", "mimeType": .string(docMime), "parents": [.string(programFolder)], "webViewLink": .string("https://docs.google.com/document/d/\(agendaDoc)/edit")],
        sheet: ["id": .string(sheet), "name": "Budget", "mimeType": "application/vnd.google-apps.spreadsheet", "parents": [.string(programFolder)]],
        "rootFolder00000001": ["id": "rootFolder00000001", "name": "Study Tours", "mimeType": .string(folderMime), "parents": []],
    ]
    private(set) var createdDocs: [(title: String, html: String, parent: String)] = []
    private(set) var sent: [OutgoingMail] = []
    private(set) var searches: [String] = []

    func fileMetadata(_ id: String) async throws -> JSONValue {
        guard let f = lock.withLock({ files[id] }) else { throw AppError("File not found: \(id)") }
        return f
    }
    func listFolder(_ id: String) async throws -> [JSONValue] {
        lock.withLock { files.values.filter { $0["parents"]?.array?.contains(.string(id)) ?? false }.sorted { ($0["name"]?.string ?? "") < ($1["name"]?.string ?? "") } }
    }
    func documentText(_ id: String) async throws -> String { "Day 1: Visit to the Example Ministry. Passport number C01X00T47." }
    func createDocument(title: String, html: String, parent: String) async throws -> String {
        lock.withLock { createdDocs.append((title, html, parent)) }
        return "docNew000000000001"
    }
    func searchMail(query: String, max: Int) async throws -> [MailMessage] {
        lock.withLock { searches.append(query) }
        return [mail("18c0a1b2c3d4e5f6", subject: "Visit on 7 September")]
    }
    func mailMessage(_ id: String) async throws -> MailMessage {
        var m = mail(id, subject: "Visit on 7 September")
        m.rfcMessageId = "<abc@example.com>"; m.references = "<root@example.com>"
        return m
    }
    func sendMail(_ m: OutgoingMail) async throws -> String {
        lock.withLock { sent.append(m) }
        return "18c0ffffffffffff"
    }

    private func mail(_ id: String, subject: String) -> MailMessage {
        MailMessage(id: id, threadId: "18c0a1b2c3d4e000", from: "Jane Doe <jane.doe@example.com>", to: "team@example.org",
                    subject: subject, date: Date(timeIntervalSince1970: 1_800_000_000), snippet: "Dear team",
                    body: "Dear team, we look forward to your visit.", labelIds: [])
    }
}

private let scope = ProgramScope(programId: "701000000000002", programName: "2027.09 Brussels Study Tour",
                                 driveFolderId: "https://drive.google.com/drive/folders/\(programFolder)")

private func drive(_ g: FakeGoogle) -> GoogleDriveIntegration { GoogleDriveIntegration(api: g, isConnected: { true }) }
private func gmail(_ g: FakeGoogle) -> GmailIntegration { GmailIntegration(api: g, isConnected: { true }) }
private func tool(_ i: some AssistantIntegration, _ name: String) -> AssistantTool { i.tools.first { $0.spec.name == name }! }

final class GoogleHelpersTests: XCTestCase {
    func testFileIdFromUrls() {
        XCTAssertEqual(GoogleIds.fileId(from: "https://docs.google.com/document/d/1AbC_dEf-123456/edit?tab=t.0"), "1AbC_dEf-123456")
        XCTAssertEqual(GoogleIds.fileId(from: "https://drive.google.com/drive/folders/1Folder_ABCDEF?usp=sharing"), "1Folder_ABCDEF")
        XCTAssertEqual(GoogleIds.fileId(from: "https://drive.google.com/open?id=1OpenId123456"), "1OpenId123456")
        XCTAssertEqual(GoogleIds.fileId(from: " 1BareId_123456 "), "1BareId_123456")
        XCTAssertNil(GoogleIds.fileId(from: "x' in parents or '1"))
        XCTAssertNil(GoogleIds.fileId(from: ""))
    }

    func testEmailAddresses() {
        XCTAssertTrue(GoogleIds.isEmail("jane.doe@example.com"))
        XCTAssertFalse(GoogleIds.isEmail("jane.doe@example"))
        XCTAssertFalse(GoogleIds.isEmail("a@example.com\nBcc: x@example.com"))
        XCTAssertFalse(GoogleIds.isEmail("Jane <jane@example.com>"))
    }

    func testMarkdown() {
        let h = SimpleMarkdown.html("# Agenda\n\nDay **one** at *nine*.\n- Visit <Ministry>\n- [Map](https://example.com/map)\n\n1. First\n2. Second")
        XCTAssertTrue(h.contains("<h1>Agenda</h1>"))
        XCTAssertTrue(h.contains("<p>Day <b>one</b> at <i>nine</i>.</p>"))
        XCTAssertTrue(h.contains("<ul>\n<li>Visit &lt;Ministry&gt;</li>\n<li><a href=\"https://example.com/map\">Map</a></li>\n</ul>"))
        XCTAssertTrue(h.contains("<ol>\n<li>First</li>\n<li>Second</li>\n</ol>"))
    }

    func testToolDefinitionsAreValid() {
        let g = FakeGoogle()
        XCTAssertEqual(ToolRegistry([drive(g), gmail(g)]).validationErrors(), [])
    }
}

final class GoogleDriveToolTests: XCTestCase {
    func testListDefaultsToTheProgramFolder() async throws {
        let out = try await tool(drive(FakeGoogle()), "google_list_folder").run([:], nil, scope: scope)
        XCTAssertEqual(out.content["folder"], "2027.09 Brussels Study Tour")
        XCTAssertEqual(out.content["files"]?.array?.compactMap { $0["kind"]?.string }, ["document", "spreadsheet", "folder"])
        XCTAssertEqual(out.summary, "Listed “2027.09 Brussels Study Tour” — 3 items")
    }

    func testAnyFolderCanBeListed() async throws {
        let out = try await tool(drive(FakeGoogle()), "google_list_folder").run(["folder": .string(otherFolder)], nil, scope: scope)
        XCTAssertEqual(out.content["folder"], "2026.09 Brussels Study Tour")
    }

    func testReadDocAndOnlyDocs() async throws {
        let t = tool(drive(FakeGoogle()), "google_read_doc")
        let out = try await t.run(["file": .string("https://docs.google.com/document/d/\(agendaDoc)/edit")], nil)
        XCTAssertTrue(out.content["text"]?.string?.hasPrefix("Day 1") ?? false)
        do { _ = try await t.run(["file": .string(sheet)], nil); XCTFail("expected refusal") }
        catch { XCTAssertTrue(error.localizedDescription.contains("spreadsheet")) }
    }

    func testPassportLikeNumbersAreMaskedByTheEngine() async {
        let p = Script([ChatTurn(parts: [.toolCall(id: "1", name: "google_read_doc", arguments: ["file": .string(agendaDoc)])], stop: .toolCalls),
                        ChatTurn(parts: [.text("Done.")], stop: .done)])
        let out = await ChatEngine(provider: p, registry: ToolRegistry([drive(FakeGoogle())]), scope: scope,
                                   approve: { _, _ in .approved }).respond(system: "", history: [.user("Read it")])
        guard case let .toolResult(_, content, _)? = out.messages[1].parts.first else { return XCTFail() }
        XCTAssertFalse(content.contains("C01X00T47"))
        XCTAssertTrue(content.contains("[REDACTED]"))
    }

    func testCreateDocInTheProgramFolder() async throws {
        let g = FakeGoogle()
        let i = drive(g)
        let t = tool(i, "google_create_doc")
        let plan = try await t.makePlan(["title": "Welcome letter", "markdown": "# Welcome\n\nDear delegation,"], scope)
        XCTAssertEqual(plan.title, "May I proceed to create the document “Welcome letter” in “2027.09 Brussels Study Tour”?")
        XCTAssertEqual(plan.rows.last?.new, "# Welcome / Dear delegation,")
        let v = try await ToolRegistry([i]).scopeViolations(of: plan, in: scope)
        XCTAssertEqual(v, [])
        let out = try await t.run([:], plan)
        XCTAssertEqual(g.createdDocs.first?.parent, programFolder)
        XCTAssertTrue(g.createdDocs.first?.html.contains("<h1>Welcome</h1>") ?? false)
        XCTAssertEqual(out.links.first?.url, "https://docs.google.com/document/d/docNew000000000001/edit")
    }

    func testSubfoldersAreInScopeOtherFoldersAreNot() async throws {
        let i = drive(FakeGoogle())
        func violations(_ folder: String) async throws -> [String] {
            let plan = try await tool(i, "google_create_doc").makePlan(["title": "x", "markdown": "y", "folder": .string(folder)], scope)
            return try await ToolRegistry([i]).scopeViolations(of: plan, in: scope)
        }
        let deep = try await violations(deepFolder)
        XCTAssertEqual(deep, [])
        let other = try await violations(otherFolder)
        XCTAssertEqual(other, ["new document: not in the selected program's Drive folder"])
        let noFolder = try await i.scopeViolations([.new(system: "google", object: "document", fields: ["parent": .string(deepFolder)])],
                                                   in: ProgramScope(programId: "701000000000002", programName: "x"))
        XCTAssertEqual(noFolder.count, 1)
    }
}

final class GmailToolTests: XCTestCase {
    func testSearchAndRead() async throws {
        let g = FakeGoogle()
        let found = try await tool(gmail(g), "gmail_search").run(["query": "from:jane.doe@example.com", "max": 500], nil)
        XCTAssertEqual(found.content["messages"]?.array?.first?["subject"], "Visit on 7 September")
        XCTAssertEqual(g.searches, ["from:jane.doe@example.com"])
        let m = try await tool(gmail(g), "gmail_read").run(["id": "18c0a1b2c3d4e5f6"], nil)
        XCTAssertEqual(m.content["body"], "Dear team, we look forward to your visit.")
        do { _ = try await tool(gmail(g), "gmail_read").run(["id": "../drafts"], nil); XCTFail() } catch {}
    }

    func testSendShowsTheWholeEmailAndSendsExactlyIt() async throws {
        let g = FakeGoogle()
        let t = tool(gmail(g), "gmail_send")
        let plan = try await t.makePlan(["to": ["Jane Doe <jane.doe@example.com>"], "cc": ["john.doe@example.com"],
                                         "subject": "Our visit\r\nBcc: x@example.com", "body": "Dear Ms Doe,\n\nThank you."], scope)
        XCTAssertEqual(plan.title, "May I proceed to send this email to 2 recipients?")
        XCTAssertEqual(plan.rows.map(\.field), ["to", "cc", "subject", "text"])
        XCTAssertEqual(plan.rows[2].new, "Our visit Bcc: x@example.com", "no header injection")
        XCTAssertEqual(plan.rows[3].new, "Dear Ms Doe,\n\nThank you.")
        XCTAssertTrue(plan.warnings.first?.contains("cannot be recalled") ?? false)
        XCTAssertTrue(g.sent.isEmpty, "planning sends nothing")
        _ = try await t.run(["to": ["someone.else@example.com"]], plan)
        XCTAssertEqual(g.sent.first?.to, ["jane.doe@example.com"])
        XCTAssertEqual(g.sent.first?.cc, ["john.doe@example.com"])
    }

    func testReplyThreadsAndDefaultsTheSubject() async throws {
        let g = FakeGoogle()
        let t = tool(gmail(g), "gmail_send")
        let plan = try await t.makePlan(["to": ["jane.doe@example.com"], "body": "Thank you.", "replyTo": "18c0a1b2c3d4e5f6"], scope)
        XCTAssertEqual(plan.rows.map(\.field), ["to", "subject", "in reply to", "text"])
        _ = try await t.run([:], plan)
        XCTAssertEqual(g.sent.first?.subject, "Re: Visit on 7 September")
        XCTAssertEqual(g.sent.first?.threadId, "18c0a1b2c3d4e000")
        XCTAssertEqual(g.sent.first?.inReplyTo, "<abc@example.com>")
        XCTAssertEqual(g.sent.first?.references, "<root@example.com> <abc@example.com>")
    }

    func testSendRefusals() async {
        let t = tool(gmail(FakeGoogle()), "gmail_send")
        func reason(_ a: JSONValue) async -> String {
            do { _ = try await t.makePlan(a, scope); return "" } catch { return error.localizedDescription }
        }
        let noRecipient = await reason(["to": [], "subject": "x", "body": "y"])
        XCTAssertTrue(noRecipient.contains("recipient"))
        let badAddress = await reason(["to": ["not-an-address"], "subject": "x", "body": "y"])
        XCTAssertTrue(badAddress.contains("Not valid email addresses"))
        let noSubject = await reason(["to": ["jane.doe@example.com"], "body": "y"])
        XCTAssertTrue(noSubject.contains("subject"))
    }

    func testSendingFollowsTheReadOnlySwitch() async {
        let g = FakeGoogle()
        let p = Script([ChatTurn(parts: [.toolCall(id: "1", name: "gmail_send",
                                                   arguments: ["to": ["jane.doe@example.com"], "subject": "Hi", "body": "Hello"])], stop: .toolCalls),
                        ChatTurn(parts: [.text("…")], stop: .done)])
        let out = await ChatEngine(provider: p, registry: ToolRegistry([gmail(g)]), scope: scope, approve: { _, _ in .approved })
            .respond(system: "", history: [.user("Write to Jane")])
        guard case let .toolResult(_, content, isError)? = out.messages[1].parts.first else { return XCTFail() }
        XCTAssertTrue(isError)
        XCTAssertTrue(content.contains("read_only_mode"))
        XCTAssertTrue(g.sent.isEmpty)
    }
}

final class BillNeutralityTests: XCTestCase {
    func testVoiceIsUnpoliticalAndImpersonal() {
        let v = BillPersona.voice
        XCTAssertTrue(v.contains("neither American nor European"))
        XCTAssertTrue(v.contains("share nothing personal"))
        XCTAssertTrue(v.contains("unpolitical and bipartisan"))
        XCTAssertTrue(v.contains("not affiliated with any party in Europe, the United States or elsewhere"))
        XCTAssertTrue(v.contains("neither confirm nor deny personal facts or contested political claims"))
        XCTAssertTrue(v.contains("describe political organizations, institutions and parties of any country factually"))
    }

    func testVoiceLimitsTheTopics() {
        let v = BillPersona.voice
        XCTAssertTrue(v.contains("You answer only questions about these subjects"))
        XCTAssertTrue(v.contains("Fulbright Program"))
        XCTAssertTrue(v.contains("anything that a record in one of these systems refers to"))
        XCTAssertTrue(v.contains("For any other subject, decline politely"))
    }
}

private final class Script: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var turns: [ChatTurn]
    init(_ t: [ChatTurn]) { turns = t }
    func send(system: String, messages: [AssistantMessage], tools: [ToolSpec],
              onText: @escaping @Sendable (String) -> Void) async throws -> ChatTurn {
        lock.withLock { turns.isEmpty ? ChatTurn(parts: [.text("…")], stop: .done) : turns.removeFirst() }
    }
}
