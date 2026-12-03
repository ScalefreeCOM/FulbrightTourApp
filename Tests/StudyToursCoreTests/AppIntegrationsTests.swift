import XCTest
@testable import StudyToursCore

/// Bill's tools for the calendar, the team chat, Drive search/slides/comments and the app's tour data
/// (fictitious data only).
private final class Fake: GoogleAPI, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var posted: [(space: String, text: String)] = []
    private(set) var eventRange: (Date, Date)?

    func fileMetadata(_ id: String) async throws -> JSONValue {
        ["id": .string(id), "name": "Agenda slides", "mimeType": "application/vnd.google-apps.presentation",
         "webViewLink": .string("https://docs.google.com/presentation/d/\(id)/edit")]
    }
    func listFolder(_ id: String) async throws -> [JSONValue] { [] }
    func documentText(_ id: String) async throws -> String { "" }
    func createDocument(title: String, html: String, parent: String) async throws -> String { "" }
    func searchMail(query: String, max: Int) async throws -> [MailMessage] { [] }
    func mailMessage(_ id: String) async throws -> MailMessage { throw AppError("none") }
    func sendMail(_ mail: OutgoingMail) async throws -> String { "" }

    func searchFiles(name: String, mimeType: String?, max: Int) async throws -> [JSONValue] {
        [["id": "docReport00000001", "name": .string("Report \(name)"), "mimeType": .string(mimeType ?? "application/pdf"),
          "webViewLink": "https://docs.google.com/document/d/docReport00000001/edit"]]
    }
    func presentationText(_ id: String) async throws -> (title: String, slides: [String]) { ("Agenda", ["Day 1", "Day 2\nExample Ministry"]) }
    func comments(_ id: String) async throws -> [String] { ["Jane Doe: Please check the date."] }
    func calendarEvents(calendarId: String, from: Date, to: Date) async throws -> [JSONValue] {
        lock.withLock { eventRange = (from, to) }
        return [["summary": "Visit Example Ministry", "start": ["dateTime": "2026-09-30T10:00:00+02:00"],
                 "end": ["dateTime": "2026-09-30T11:30:00+02:00"], "location": "Example Street 1", "htmlLink": "https://calendar.google.com/x"]]
    }
    func teamChatMessages(space: String, max: Int) async throws -> [ChatMessage] {
        [ChatMessage(id: "\(space)/messages/1", senderId: "users/1", senderName: "Jane Doe", text: "Bus at 9?", created: Date(timeIntervalSince1970: 1_790_000_000))]
    }
    func postTeamChat(space: String, text: String) async throws { lock.withLock { posted.append((space, text)) } }
}

final class AppIntegrationsTests: XCTestCase {
    private let program = ProgramScope(programId: "701A", programName: "2026.09 Example Study Tour")

    private func time(_ s: String) -> Date { TourIntegration.time(s)! }

    func testAllNewToolsAreValid() {
        let g = Fake()
        let registry = ToolRegistry([
            GoogleDriveIntegration(api: g, isConnected: { true }),
            GoogleCalendarIntegration(api: g, isConnected: { true }, tour: { nil }),
            TeamChatIntegration(api: g, isConnected: { true }, space: { nil }),
            TourIntegration(access: TourAccess(agenda: { nil }, saveAgenda: { _ in }, feedback: { nil })),
        ])
        XCTAssertEqual(registry.validationErrors(), [])
        for n in ["google_search_files", "google_read_slides", "google_doc_comments", "calendar_events", "chat_read", "chat_post",
                  "tour_agenda", "tour_agenda_save", "tour_feedback"] {
            XCTAssertNotNil(registry.tool(named: n), n)
        }
        XCTAssertEqual(registry.tool(named: "calendar_events")?.spec.kind, .read)   // calendar changes go through the agenda
    }

    func testDriveSearchSlidesAndComments() async throws {
        let d = GoogleDriveIntegration(api: Fake(), isConnected: { true })
        func tool(_ n: String) -> AssistantTool { d.tools.first { $0.spec.name == n }! }
        let found = try await tool("google_search_files").run(["name": "Brussels", "kind": "document"], nil)
        XCTAssertEqual(found.content["files"]?.array?.first?["kind"]?.string, "document")
        do { _ = try await tool("google_search_files").run(["name": "x", "kind": "video"], nil); XCTFail() } catch {}
        let slides = try await tool("google_read_slides").run(["file": "https://docs.google.com/presentation/d/slidesAgenda0001/edit"], nil)
        XCTAssertEqual(slides.content["slides"]?.array?.last?["text"]?.string, "Day 2\nExample Ministry")
        let comments = try await tool("google_doc_comments").run(["file": "slidesAgenda0001"], nil)
        XCTAssertEqual(comments.content["openComments"]?.array?.first?.string, "Jane Doe: Please check the date.")
    }

    func testSlidesTextFromThePresentation() {
        let p: JSONValue = ["title": "Agenda", "slides": [
            ["pageElements": [["shape": ["text": ["textElements": [["textRun": ["content": "Day 1\n"]]]]]],
                              ["table": ["tableRows": [["tableCells": [["text": ["textElements": [["textRun": ["content": "10:00"]]]]],
                                                                     ["text": ["textElements": [["textRun": ["content": "Example Ministry"]]]]]]]]]]]]]]
        let r = GoogleIds.slidesText(p)
        XCTAssertEqual(r.slides, ["Day 1\n10:00 | Example Ministry"])
    }

    func testCalendarDefaultsToTheTourDays() async throws {
        let g = Fake()
        let start = time("2026-09-30T00:00"), end = time("2026-10-03T00:00")
        let c = GoogleCalendarIntegration(api: g, isConnected: { true }, tour: { ("primary", start, end) })
        let out = try await c.tools[0].run([:], nil)
        XCTAssertEqual(out.content["events"]?.array?.first?["title"]?.string, "Visit Example Ministry")
        XCTAssertEqual(g.eventRange?.0, start)
        XCTAssertEqual(g.eventRange?.1, time("2026-10-04T00:00"))   // through the last day
        let none = GoogleCalendarIntegration(api: g, isConnected: { true }, tour: { nil })
        do { _ = try await none.tools[0].run([:], nil); XCTFail() } catch {}
    }

    func testChatReadsAndPostsOnlyToTheTeamSpace() async throws {
        let g = Fake()
        let chat = TeamChatIntegration(api: g, isConnected: { true }, space: { "spaces/TEAM" })
        let read = try await chat.tools[0].run([:], nil)
        XCTAssertEqual(read.content["messages"]?.array?.first?["from"]?.string, "Jane Doe")
        let post = chat.tools[1]
        let plan = try await post.plan!(["text": "Bus leaves at 9:00."], program)
        let ok = try await chat.scopeViolations(plan.targets, in: program)
        XCTAssertEqual(ok, [])
        _ = try await post.run(["text": "Bus leaves at 9:00."], plan)
        XCTAssertEqual(g.posted.first?.space, "spaces/TEAM")
        let elsewhere = ActionPlan(title: "", targets: [.new(system: "chat", object: "message", fields: ["space": "spaces/OTHER"])])
        let bad = try await chat.scopeViolations(elsewhere.targets, in: program)
        XCTAssertFalse(bad.isEmpty)
    }

    func testAgendaSaveAddsAndChangesOnlyNonVisitEntries() async throws {
        final class Box: @unchecked Sendable { var items: [AgendaItem] = []; var saved: [AgendaItem] = [] }
        let box = Box()
        var visit = AgendaItem(title: "Example Ministry", kind: .visit, start: time("2026-09-30T10:00"), end: time("2026-09-30T11:30"))
        visit.opportunityId = "006A"
        let dinner = AgendaItem(title: "Dinner", kind: .meal, start: time("2026-09-30T19:00"), end: time("2026-09-30T21:00"))
        box.items = [visit, dinner]
        let tour = TourIntegration(access: TourAccess(agenda: { ("701A", box.items) }, saveAgenda: { box.saved.append($0) }, feedback: { nil }))
        let save = tour.tools.first { $0.spec.name == "tour_agenda_save" }!

        let list = try await tour.tools[0].run([:], nil)
        XCTAssertEqual(list.content["agenda"]?.array?.first?["fromHostVisit"], .bool(true))

        // change the dinner's time: shown on the card, end follows the start
        let change = try await save.plan!(["id": .string(dinner.id.uuidString), "start": "2026-09-30T19:30"], program)
        XCTAssertEqual(change.rows.map(\.field), ["start", "end"])
        let changeOK = try await tour.scopeViolations(change.targets, in: program)
        XCTAssertEqual(changeOK, [])
        _ = try await save.run([:], change)
        XCTAssertEqual(box.saved.first?.start, time("2026-09-30T19:30"))
        XCTAssertEqual(box.saved.first?.end, time("2026-09-30T21:30"))

        // add a new entry
        let add = try await save.plan!(["title": "Walking tour", "kind": "City tour", "start": "2026-10-01T15:00", "end": "2026-10-01T17:00"], program)
        let addOK = try await tour.scopeViolations(add.targets, in: program)
        XCTAssertEqual(addOK, [])

        // host visits are refused; another program is out of scope
        do { _ = try await save.plan!(["id": .string(visit.id.uuidString), "start": "2026-09-30T12:00"], program); XCTFail() } catch {}
        let other = ProgramScope(programId: "701B", programName: "Other")
        let outside = try await tour.scopeViolations(add.targets, in: other)
        XCTAssertFalse(outside.isEmpty)
    }

    func testFeedbackKeepsAnswersAnonymous() async throws {
        let summary = Feedback.Summary(responseCount: 2, roles: .init(consent: nil, name: nil, quoteSources: []),
                                       ratings: [.init(question: "Overall?", average: 4.56, low: 1, high: 5, count: 2)], choices: [],
                                       quotes: [.init(id: "Q1", text: "Eye-opening.", attribution: "Jane Doe", question: "Quote?")],
                                       consented: 1, named: 1,
                                       answers: [.init(id: "A1", text: "Too rushed.", attribution: nil, question: "Pacing?")])
        let tour = TourIntegration(access: TourAccess(agenda: { nil }, saveAgenda: { _ in }, feedback: { summary }))
        let out = try await tour.tools.first { $0.spec.name == "tour_feedback" }!.run([:], nil)
        XCTAssertEqual(out.content["ratings"]?.array?.first?["average"], .number(4.6))
        XCTAssertEqual(out.content["publishableQuotes"]?.array?.first?["by"]?.string, "Jane Doe")
        let answer = out.content["anonymousAnswers"]?.array?.first
        XCTAssertEqual(answer?["text"]?.string, "Too rushed.")
        XCTAssertNil(answer?["by"])
    }
}
