import XCTest
@testable import StudyToursCore

final class BillConversationTests: XCTestCase {

    func testContextNoteOnlyWhenItChanges() {
        var c = BillConversation()
        XCTAssertTrue(c.isEmpty)
        c.addUserMessage("Hello", context: "ctx A")
        c.addUserMessage("And now?", context: "ctx A")
        c.addUserMessage("Changes allowed now", context: "ctx B")
        XCTAssertEqual(c.messages.map(\.role), [.system, .user, .user, .system, .user])
        XCTAssertEqual(c.lastContext, "ctx B")
        XCTAssertFalse(c.isEmpty)
    }

    func testItemsHideContextAndToolResults() {
        var c = BillConversation()
        c.addUserMessage("Which visits are open?", context: "ctx")
        c.apply(.message(AssistantMessage(role: .assistant, parts: [
            .text("One moment."), .toolCall(id: "t1", name: "salesforce_query", arguments: [:]),
        ])))
        c.apply(.toolStarted(id: "t1", name: "salesforce_query"))
        XCTAssertEqual(c.activities["t1"]?.finished, false)
        c.apply(.toolFinished(id: "t1", name: "salesforce_query", summary: "Queried Opportunity — 2 records",
                              links: [ToolLink(title: "x", url: "https://example.com/x")], isError: false))
        c.apply(.message(AssistantMessage(role: .user, parts: [.toolResult(id: "t1", content: "{}", isError: false)])))
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.text("Two visits are open.")])))

        let items = c.items
        XCTAssertEqual(items.count, 4)
        guard case .user(_, "Which visits are open?") = items[0],
              case .bill(_, "One moment.") = items[1],
              case let .tool("t1", activity) = items[2],
              case .bill(_, "Two visits are open.") = items[3] else { return XCTFail("\(items)") }
        XCTAssertEqual(activity.summary, "Queried Opportunity — 2 records")
        XCTAssertTrue(activity.finished)
    }

    func testRestoredChatClosesCallsThatNeverRan() throws {
        var c = BillConversation()
        c.addUserMessage("Update it", context: "ctx")
        c.apply(.message(AssistantMessage(role: .assistant, parts: [.toolCall(id: "w1", name: "salesforce_update", arguments: [:])])))
        // the app quit while the approval card was open
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bill-\(UUID().uuidString).json")
        defer { BillConversation.delete(at: url) }
        try c.save(to: url)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        let restored = try XCTUnwrap(BillConversation.load(from: url))
        XCTAssertEqual(restored.id, c.id)
        guard case let .toolResult("w1", content, true)? = restored.messages.last?.parts.first else { return XCTFail() }
        XCTAssertTrue(content.contains("closed before this ran"))
        XCTAssertEqual(restored.activities["w1"]?.summary, "Not run: the app was closed")
        var again = restored
        XCTAssertFalse(again.closeOpenToolCalls(), "nothing left to close")
    }

    func testMissingOrBrokenFileGivesNoConversation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bill-\(UUID().uuidString).json")
        XCTAssertNil(BillConversation.load(from: url))
        try Data("not json".utf8).write(to: url)
        defer { BillConversation.delete(at: url) }
        XCTAssertNil(BillConversation.load(from: url))
    }

    func testCurrentPhaseIsTheFirstWithOpenTasks() {
        var a = TaskItem(phase: .setup, title: "a", role: "", offsetDays: 0); a.done = true
        let b = TaskItem(phase: .outreach, title: "b", role: "", offsetDays: 0)
        let c = TaskItem(phase: .tour, title: "c", role: "", offsetDays: 0)
        XCTAssertEqual(BillPersona.currentPhase(of: [a, b, c]), .outreach)
        XCTAssertNil(BillPersona.currentPhase(of: []))
        var d = b; d.done = true
        var e = c; e.done = true
        XCTAssertEqual(BillPersona.currentPhase(of: [a, d, e]), .wrapup)
    }
}
